const std = @import("std");
const vk = @import("vulkan");
const glfw = @import("glfw");
const zlm = @import("zlm").as(f16);

const GraphicsContext = @import("graphics_context.zig").GraphicsContext;
const Swapchain = @import("swapchain.zig").Swapchain;
const Allocator = std.mem.Allocator;

const vert_spv align(@alignOf(u32)) = @embedFile("vertex_shader").*;
const frag_spv align(@alignOf(u32)) = @embedFile("fragment_shader").*;

const app_name = "crumble";
const major_ver = 0;
const minor_ver = 0;
const fix_ver = 0;
const window_name = std.fmt.comptimePrint("{s} {d}.{d}.{d}", .{ app_name, major_ver, minor_ver, fix_ver });

const UniformBufferObject = struct {
    model: zlm.Mat4,
    view: zlm.Mat4,
    proj: zlm.Mat4,
};
const MAX_FRAMES_IN_FLIGHT = 2;

const Vertex = struct {
    const binding_description = vk.VertexInputBindingDescription{
        .binding = 0,
        .stride = @sizeOf(Vertex),
        .input_rate = .vertex,
    };

    const attribute_description = [_]vk.VertexInputAttributeDescription{
        .{
            .binding = 0,
            .location = 0,
            .format = .r32g32_sfloat,
            .offset = @offsetOf(Vertex, "pos"),
        },
        .{
            .binding = 0,
            .location = 1,
            .format = .r32g32b32_sfloat,
            .offset = @offsetOf(Vertex, "color"),
        },
    };

    pos: [2]f32,
    color: [3]f32,
};

const init_vertices = [_]Vertex{
    .{ .pos = .{ -1, -1 }, .color = .{ 1, 0, 0 } },
    .{ .pos = .{ 0, -1 }, .color = .{ 0, 1, 0 } },
    .{ .pos = .{ 1, -1 }, .color = .{ 0, 0, 1 } },
    .{ .pos = .{ -1, 0 }, .color = .{ 0, 1, 1 } },
    .{ .pos = .{ 0, 0 }, .color = .{ 1, 0, 1 } },
    .{ .pos = .{ 1, 0 }, .color = .{ 1, 1, 0 } },
    .{ .pos = .{ -1, 1 }, .color = .{ 1, 1, 1 } },
    .{ .pos = .{ 0, 1 }, .color = .{ 0.5, 0.5, 0.5 } },
    .{ .pos = .{ 1, 1 }, .color = .{ 0, 0, 0 } },
};

var vertices = init_vertices;
var x_off: f16 = 0;
const x_speed = 0.003;
const y_speed = x_speed;
var y_off: f16 = 0;

const indices = [_]u16{ 0, 1, 3, 3, 1, 4, 6, 5, 8 };

pub fn main() !void {
    try glfw.init();
    defer glfw.terminate();
    glfw.windowHint(glfw.ClientAPI, glfw.NoAPI);
    glfw.windowHint(glfw.Resizable, 0);

    if (!glfw.vulkanSupported()) {
        std.log.err("GLFW could not find libvulkan", .{});
        return error.NoVulkan;
    }

    var extent: vk.Extent2D = .{ .width = 1080, .height = 720 };

    const window = try glfw.createWindow(@intCast(extent.width), @intCast(extent.height), window_name, null, null);
    defer glfw.destroyWindow(window);

    extent.width, extent.height = blk: {
        var w: c_int = undefined;
        var h: c_int = undefined;
        glfw.getFramebufferSize(window, &w, &h);
        break :blk .{ @intCast(w), @intCast(h) };
    };

    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const gc = try GraphicsContext.init(allocator, window_name, window);
    defer gc.deinit();

    std.log.debug("Using device: {s}", .{gc.deviceName()});

    var swapchain = try Swapchain.init(&gc, allocator, extent);
    defer swapchain.deinit();

    const render_pass = try createRenderPass(&gc, swapchain);
    defer gc.dev.destroyRenderPass(render_pass, null);

    const binding_description = vk.DescriptorSetLayoutBinding{
        .binding = 0,
        .descriptor_type = vk.DescriptorType.uniform_buffer,
        .descriptor_count = 1,
        .stage_flags = vk.ShaderStageFlags{
            .vertex_bit = true,
        },
        // .p_immutable_samplers = null,
    };
    const descriptor_set_layout = try gc.dev.createDescriptorSetLayout(&.{
        .s_type = vk.StructureType.descriptor_set_layout_create_info,
        .flags = .{},
        .binding_count = 1,
        .p_bindings = &.{binding_description},
    }, null);
    defer gc.dev.destroyDescriptorSetLayout(descriptor_set_layout, null);

    const pipeline_layout = try gc.dev.createPipelineLayout(&.{
        .flags = .{},
        .set_layout_count = 0,
        .p_set_layouts = undefined,
        .push_constant_range_count = 0,
        .p_push_constant_ranges = undefined,
    }, null);
    defer gc.dev.destroyPipelineLayout(pipeline_layout, null);

    const pipeline = try createPipeline(&gc, pipeline_layout, render_pass);
    defer gc.dev.destroyPipeline(pipeline, null);

    var framebuffers = try createFramebuffers(&gc, allocator, render_pass, swapchain);
    defer destroyFramebuffers(&gc, allocator, framebuffers);

    const pool = try gc.dev.createCommandPool(&.{
        .queue_family_index = gc.graphics_queue.family,
    }, null);
    defer gc.dev.destroyCommandPool(pool, null);

    const buffer = try gc.dev.createBuffer(&.{
        .size = @sizeOf(@TypeOf(vertices)),
        .usage = .{ .transfer_dst_bit = true, .vertex_buffer_bit = true },
        .sharing_mode = .exclusive,
    }, null);
    defer gc.dev.destroyBuffer(buffer, null);
    const mem_reqs = gc.dev.getBufferMemoryRequirements(buffer);
    const memory = try gc.allocate(mem_reqs, .{ .device_local_bit = true });
    defer gc.dev.freeMemory(memory, null);
    try gc.dev.bindBufferMemory(buffer, memory, 0);

    const index_buffer = try gc.dev.createBuffer(&.{
        .size = @sizeOf(@TypeOf(indices)),
        .usage = .{ .transfer_dst_bit = true, .index_buffer_bit = true },
        .sharing_mode = .exclusive,
    }, null);
    defer gc.dev.destroyBuffer(index_buffer, null);
    const index_mem_reqs = gc.dev.getBufferMemoryRequirements(index_buffer);
    const index_memory = try gc.allocate(index_mem_reqs, .{ .device_local_bit = true });
    defer gc.dev.freeMemory(index_memory, null);
    try gc.dev.bindBufferMemory(index_buffer, index_memory, 0);

    var uniform_buffers: [MAX_FRAMES_IN_FLIGHT]vk.Buffer = undefined;
    var uniform_memories: [MAX_FRAMES_IN_FLIGHT]vk.DeviceMemory = undefined;
    var uniform_data: [MAX_FRAMES_IN_FLIGHT]?*anyopaque = undefined;

    for (0..MAX_FRAMES_IN_FLIGHT) |i| {
        uniform_buffers[i] = try gc.dev.createBuffer(&.{
            .size = @sizeOf(UniformBufferObject),
            .usage = .{ .uniform_buffer_bit = true },
            .sharing_mode = .exclusive,
        }, null);
        defer gc.dev.destroyBuffer(uniform_buffers[i], null);
        const uniform_mem_req = gc.dev.getBufferMemoryRequirements(uniform_buffers[i]);
        uniform_memories[i] = try gc.allocate(uniform_mem_req, .{ .host_visible_bit = true, .host_coherent_bit = true });
        defer gc.dev.freeMemory(uniform_memories[i], null);
        try gc.dev.bindBufferMemory(uniform_buffers[i], uniform_memories[i], 0);
        {
            uniform_data[i] = try gc.dev.mapMemory(uniform_memories[i], 0, vk.WHOLE_SIZE, .{});
            defer gc.dev.unmapMemory(uniform_memories[i]);
        }
    }

    const descriptor_pool = try gc.dev.createDescriptorPool(&.{
        .pool_size_count = 1,
        .p_pool_sizes = &[1]vk.DescriptorPoolSize{.{
            .type = vk.DescriptorType.uniform_buffer,
            .descriptor_count = MAX_FRAMES_IN_FLIGHT,
        }},
        .max_sets = MAX_FRAMES_IN_FLIGHT,
    }, null);
    defer gc.dev.destroyDescriptorPool(descriptor_pool, null);

    var descriptor_sets: [MAX_FRAMES_IN_FLIGHT]vk.DescriptorSet = undefined;
    @memset(&descriptor_sets, vk.DescriptorSet.null_handle);
    var set_layouts: [MAX_FRAMES_IN_FLIGHT]vk.DescriptorSetLayout = undefined;
    @memset(&set_layouts, descriptor_set_layout);

    try gc.dev.allocateDescriptorSets(&.{
        .descriptor_pool = descriptor_pool,
        .descriptor_set_count = MAX_FRAMES_IN_FLIGHT,
        .p_set_layouts = set_layouts[0..],
    }, descriptor_sets[0..]);

    // TODO something causing a seg fault on start here.
    for (0..MAX_FRAMES_IN_FLIGHT) |i| {
        const buffer_info: *const vk.DescriptorBufferInfo = &.{
            .buffer = uniform_buffers[i],
            .offset = 0,
            .range = @sizeOf(UniformBufferObject),
        };
        var di: i8 = 0;
        std.debug.print("DEBUG {d}:{d}, {d}", .{ i, di, descriptor_sets.len });
        di += 1;
        const buffer_info_slice = buffer_info[0..1];
        const write_set: *const vk.WriteDescriptorSet = &.{
            .dst_set = descriptor_sets[i],
            .dst_binding = 0,
            .dst_array_element = 0,
            .descriptor_type = vk.DescriptorType.uniform_buffer,
            .descriptor_count = 1,
            .p_buffer_info = buffer_info_slice,
            .p_image_info = &.{},
            .p_texel_buffer_view = &.{},
        };
        const write_set_slice = write_set[0..1];
        std.debug.print("DEBUG {d}:{d}, {d}", .{ i, di, write_set_slice.len });
        di += 1;
        // TODO This seg fauls, but I imagine it's an issue with the consts declared just above.
        // gc.dev.updateDescriptorSets(1, write_set_slice, 0, null);
        std.debug.print("DEBUG {d}:{d}", .{ i, di });
    }

    try uploadVertices(&gc, pool, buffer);
    try uploadIndices(&gc, pool, index_buffer);

    var cmdbufs = try createCommandBuffers(
        &gc,
        pool,
        allocator,
        buffer,
        index_buffer,
        swapchain.extent,
        render_pass,
        pipeline,
        framebuffers,
    );
    defer destroyCommandBuffers(&gc, pool, allocator, cmdbufs);

    var state: Swapchain.PresentState = .optimal;
    var timer = try std.time.Timer.start();
    while (!glfw.windowShouldClose(window)) {
        var w: c_int = undefined;
        var h: c_int = undefined;
        glfw.getFramebufferSize(window, &w, &h);

        // Don't present or resize swapchain while the window is minimized
        if (w == 0 or h == 0) {
            glfw.pollEvents();
            continue;
        }

        const cmdbuf = cmdbufs[swapchain.image_index];

        if (state == .suboptimal or extent.width != @as(u32, @intCast(w)) or extent.height != @as(u32, @intCast(h))) {
            extent.width = @intCast(w);
            extent.height = @intCast(h);
            try swapchain.recreate(extent);

            destroyFramebuffers(&gc, allocator, framebuffers);
            framebuffers = try createFramebuffers(&gc, allocator, render_pass, swapchain);

            destroyCommandBuffers(&gc, pool, allocator, cmdbufs);
            cmdbufs = try createCommandBuffers(
                &gc,
                pool,
                allocator,
                buffer,
                index_buffer,
                swapchain.extent,
                render_pass,
                pipeline,
                framebuffers,
            );
        }

        state = swapchain.present(cmdbuf) catch |err| switch (err) {
            error.OutOfDateKHR => Swapchain.PresentState.suboptimal,
            else => |narrow| return narrow,
        };

        if ((glfw.getKey(window, glfw.KeyEscape) == glfw.Press) or (glfw.getKey(window, glfw.KeyQ) == glfw.Press)) {
            glfw.setWindowShouldClose(window, true);
        }
        if (glfw.getKey(window, glfw.KeyH) == glfw.Press) {
            x_off -= x_speed;
        }
        if (glfw.getKey(window, glfw.KeyJ) == glfw.Press) {
            y_off += y_speed;
        }
        if (glfw.getKey(window, glfw.KeyK) == glfw.Press) {
            y_off -= y_speed;
        }
        if (glfw.getKey(window, glfw.KeyL) == glfw.Press) {
            x_off += x_speed;
        }
        if (glfw.getKey(window, glfw.KeyR) == glfw.Press) {
            y_off = 0;
            x_off = 0;
        }

        for (&vertices, init_vertices) |*vert, ivert| {
            vert.pos[0] = ivert.pos[0] + x_off;
            vert.pos[1] = ivert.pos[1] + y_off;
        }
        const time: f16 = @floatFromInt(timer.lap());
        const fWidth: f16 = @floatFromInt(swapchain.extent.width);
        const fHeight: f16 = @floatFromInt(swapchain.extent.height);
        const t_mod = zlm.Mat4.createAngleAxis(zlm.vec3(0, 0, 1), time * zlm.toRadians(90));
        const t_view = zlm.Mat4.createLookAt(zlm.vec3(2, 2, 2), zlm.vec3(0, 0, 0), zlm.vec3(0, 0, 1));
        const t_proj = zlm.Mat4.createPerspective(zlm.toRadians(45), fWidth / fHeight, 0.1, 10);
        var ubo = UniformBufferObject{ .model = t_mod, .view = t_view, .proj = t_proj };
        // const gpu_uniform: *anyopaque = uniform_data[0].?;
        // @memcpy(gpu_uniform, &ubo);
        uniform_data[0] = &ubo;
        try uploadVertices(&gc, pool, buffer);
        // try uploadIndices(&gc, pool, index_buffer);
        glfw.pollEvents();
    }
    try swapchain.waitForAllFences();
    try gc.dev.deviceWaitIdle();
}

//TODO look at storing Vertices and Indices in the same buffer, 'aliasing' apparently.
fn uploadIndices(gc: *const GraphicsContext, pool: vk.CommandPool, buffer: vk.Buffer) !void {
    const staging_buffer = try gc.dev.createBuffer(&.{
        .size = @sizeOf(@TypeOf(indices)),
        .usage = .{ .transfer_src_bit = true },
        .sharing_mode = .exclusive,
    }, null);
    defer gc.dev.destroyBuffer(staging_buffer, null);
    const mem_reqs = gc.dev.getBufferMemoryRequirements(staging_buffer);
    const staging_memory = try gc.allocate(mem_reqs, .{ .host_visible_bit = true, .host_coherent_bit = true });
    defer gc.dev.freeMemory(staging_memory, null);
    try gc.dev.bindBufferMemory(staging_buffer, staging_memory, 0);

    {
        const data = try gc.dev.mapMemory(staging_memory, 0, vk.WHOLE_SIZE, .{});
        defer gc.dev.unmapMemory(staging_memory);

        const gpu_indices: [*]u16 = @ptrCast(@alignCast(data));
        @memcpy(gpu_indices, indices[0..]);
    }

    try copyBuffer(gc, pool, buffer, staging_buffer, @sizeOf(@TypeOf(indices)));
}

fn uploadVertices(gc: *const GraphicsContext, pool: vk.CommandPool, buffer: vk.Buffer) !void {
    const staging_buffer = try gc.dev.createBuffer(&.{
        .size = @sizeOf(@TypeOf(vertices)),
        .usage = .{ .transfer_src_bit = true },
        .sharing_mode = .exclusive,
    }, null);
    defer gc.dev.destroyBuffer(staging_buffer, null);
    const mem_reqs = gc.dev.getBufferMemoryRequirements(staging_buffer);
    const staging_memory = try gc.allocate(mem_reqs, .{ .host_visible_bit = true, .host_coherent_bit = true });
    defer gc.dev.freeMemory(staging_memory, null);
    try gc.dev.bindBufferMemory(staging_buffer, staging_memory, 0);

    {
        const data = try gc.dev.mapMemory(staging_memory, 0, vk.WHOLE_SIZE, .{});
        defer gc.dev.unmapMemory(staging_memory);

        const gpu_vertices: [*]Vertex = @ptrCast(@alignCast(data));
        @memcpy(gpu_vertices, vertices[0..]);
    }

    try copyBuffer(gc, pool, buffer, staging_buffer, @sizeOf(@TypeOf(vertices)));
}

fn copyBuffer(gc: *const GraphicsContext, pool: vk.CommandPool, dst: vk.Buffer, src: vk.Buffer, size: vk.DeviceSize) !void {
    var cmdbuf_handle: vk.CommandBuffer = undefined;
    try gc.dev.allocateCommandBuffers(&.{
        .command_pool = pool,
        .level = .primary,
        .command_buffer_count = 1,
    }, @ptrCast(&cmdbuf_handle));
    defer gc.dev.freeCommandBuffers(pool, 1, @ptrCast(&cmdbuf_handle));

    const cmdbuf = GraphicsContext.CommandBuffer.init(cmdbuf_handle, gc.dev.wrapper);

    try cmdbuf.beginCommandBuffer(&.{
        .flags = .{ .one_time_submit_bit = true },
    });

    const region = vk.BufferCopy{
        .src_offset = 0,
        .dst_offset = 0,
        .size = size,
    };
    cmdbuf.copyBuffer(src, dst, 1, @ptrCast(&region));

    try cmdbuf.endCommandBuffer();

    const si = vk.SubmitInfo{
        .command_buffer_count = 1,
        .p_command_buffers = (&cmdbuf.handle)[0..1],
        .p_wait_dst_stage_mask = undefined,
    };
    try gc.dev.queueSubmit(gc.graphics_queue.handle, 1, @ptrCast(&si), .null_handle);
    try gc.dev.queueWaitIdle(gc.graphics_queue.handle);
}

fn createCommandBuffers(
    gc: *const GraphicsContext,
    pool: vk.CommandPool,
    allocator: Allocator,
    buffer: vk.Buffer,
    index_buffer: vk.Buffer,
    extent: vk.Extent2D,
    render_pass: vk.RenderPass,
    pipeline: vk.Pipeline,
    framebuffers: []vk.Framebuffer,
) ![]vk.CommandBuffer {
    const cmdbufs = try allocator.alloc(vk.CommandBuffer, framebuffers.len);
    errdefer allocator.free(cmdbufs);

    try gc.dev.allocateCommandBuffers(&.{
        .command_pool = pool,
        .level = .primary,
        .command_buffer_count = @intCast(cmdbufs.len),
    }, cmdbufs.ptr);
    errdefer gc.dev.freeCommandBuffers(pool, @intCast(cmdbufs.len), cmdbufs.ptr);

    const clear = vk.ClearValue{
        .color = .{ .float_32 = .{ 0, 0, 0, 1 } },
    };

    const viewport = vk.Viewport{
        .x = 0,
        .y = 0,
        .width = @floatFromInt(extent.width),
        .height = @floatFromInt(extent.height),
        .min_depth = 0,
        .max_depth = 1,
    };

    const scissor = vk.Rect2D{
        .offset = .{ .x = 0, .y = 0 },
        .extent = extent,
    };

    for (cmdbufs, framebuffers) |cmdbuf, framebuffer| {
        try gc.dev.beginCommandBuffer(cmdbuf, &.{});

        gc.dev.cmdSetViewport(cmdbuf, 0, 1, @ptrCast(&viewport));
        gc.dev.cmdSetScissor(cmdbuf, 0, 1, @ptrCast(&scissor));

        // This needs to be a separate definition - see https://github.com/ziglang/zig/issues/7627.
        const render_area = vk.Rect2D{
            .offset = .{ .x = 0, .y = 0 },
            .extent = extent,
        };

        gc.dev.cmdBeginRenderPass(cmdbuf, &.{
            .render_pass = render_pass,
            .framebuffer = framebuffer,
            .render_area = render_area,
            .clear_value_count = 1,
            .p_clear_values = @ptrCast(&clear),
        }, .@"inline");

        gc.dev.cmdBindPipeline(cmdbuf, .graphics, pipeline);
        const offset = [_]vk.DeviceSize{0};
        gc.dev.cmdBindVertexBuffers(cmdbuf, 0, 1, @ptrCast(&buffer), &offset);
        gc.dev.cmdBindIndexBuffer(cmdbuf, index_buffer, 0, vk.IndexType.uint16);
        // gc.dev.cmdDraw(cmdbuf, vertices.len, 1, 0, 0);
        gc.dev.cmdDrawIndexed(cmdbuf, indices.len, 1, 0, 0, 0);

        gc.dev.cmdEndRenderPass(cmdbuf);
        try gc.dev.endCommandBuffer(cmdbuf);
    }

    return cmdbufs;
}

fn destroyCommandBuffers(gc: *const GraphicsContext, pool: vk.CommandPool, allocator: Allocator, cmdbufs: []vk.CommandBuffer) void {
    gc.dev.freeCommandBuffers(pool, @truncate(cmdbufs.len), cmdbufs.ptr);
    allocator.free(cmdbufs);
}

fn createFramebuffers(gc: *const GraphicsContext, allocator: Allocator, render_pass: vk.RenderPass, swapchain: Swapchain) ![]vk.Framebuffer {
    const framebuffers = try allocator.alloc(vk.Framebuffer, swapchain.swap_images.len);
    errdefer allocator.free(framebuffers);

    var i: usize = 0;
    errdefer for (framebuffers[0..i]) |fb| gc.dev.destroyFramebuffer(fb, null);

    for (framebuffers) |*fb| {
        fb.* = try gc.dev.createFramebuffer(&.{
            .render_pass = render_pass,
            .attachment_count = 1,
            .p_attachments = @ptrCast(&swapchain.swap_images[i].view),
            .width = swapchain.extent.width,
            .height = swapchain.extent.height,
            .layers = 1,
        }, null);
        i += 1;
    }

    return framebuffers;
}

fn destroyFramebuffers(gc: *const GraphicsContext, allocator: Allocator, framebuffers: []const vk.Framebuffer) void {
    for (framebuffers) |fb| gc.dev.destroyFramebuffer(fb, null);
    allocator.free(framebuffers);
}

fn createRenderPass(gc: *const GraphicsContext, swapchain: Swapchain) !vk.RenderPass {
    const color_attachment = vk.AttachmentDescription{
        .format = swapchain.surface_format.format,
        .samples = .{ .@"1_bit" = true },
        .load_op = .clear,
        .store_op = .store,
        .stencil_load_op = .dont_care,
        .stencil_store_op = .dont_care,
        .initial_layout = .undefined,
        .final_layout = .present_src_khr,
    };

    const color_attachment_ref = vk.AttachmentReference{
        .attachment = 0,
        .layout = .color_attachment_optimal,
    };

    const subpass = vk.SubpassDescription{
        .pipeline_bind_point = .graphics,
        .color_attachment_count = 1,
        .p_color_attachments = @ptrCast(&color_attachment_ref),
    };

    return try gc.dev.createRenderPass(&.{
        .attachment_count = 1,
        .p_attachments = @ptrCast(&color_attachment),
        .subpass_count = 1,
        .p_subpasses = @ptrCast(&subpass),
    }, null);
}

fn createPipeline(
    gc: *const GraphicsContext,
    layout: vk.PipelineLayout,
    render_pass: vk.RenderPass,
) !vk.Pipeline {
    const vert = try gc.dev.createShaderModule(&.{
        .code_size = vert_spv.len,
        .p_code = @ptrCast(&vert_spv),
    }, null);
    defer gc.dev.destroyShaderModule(vert, null);

    const frag = try gc.dev.createShaderModule(&.{
        .code_size = frag_spv.len,
        .p_code = @ptrCast(&frag_spv),
    }, null);
    defer gc.dev.destroyShaderModule(frag, null);

    const pssci = [_]vk.PipelineShaderStageCreateInfo{
        .{
            .stage = .{ .vertex_bit = true },
            .module = vert,
            .p_name = "main",
        },
        .{
            .stage = .{ .fragment_bit = true },
            .module = frag,
            .p_name = "main",
        },
    };

    const pvisci = vk.PipelineVertexInputStateCreateInfo{
        .vertex_binding_description_count = 1,
        .p_vertex_binding_descriptions = @ptrCast(&Vertex.binding_description),
        .vertex_attribute_description_count = Vertex.attribute_description.len,
        .p_vertex_attribute_descriptions = &Vertex.attribute_description,
    };

    const piasci = vk.PipelineInputAssemblyStateCreateInfo{
        .topology = .triangle_list,
        .primitive_restart_enable = .false,
    };

    const pvsci = vk.PipelineViewportStateCreateInfo{
        .viewport_count = 1,
        .p_viewports = undefined, // set in createCommandBuffers with cmdSetViewport
        .scissor_count = 1,
        .p_scissors = undefined, // set in createCommandBuffers with cmdSetScissor
    };

    const prsci = vk.PipelineRasterizationStateCreateInfo{
        .depth_clamp_enable = .false,
        .rasterizer_discard_enable = .false,
        .polygon_mode = .fill,
        .cull_mode = .{ .back_bit = true },
        .front_face = .clockwise,
        .depth_bias_enable = .false,
        .depth_bias_constant_factor = 0,
        .depth_bias_clamp = 0,
        .depth_bias_slope_factor = 0,
        .line_width = 1,
    };

    const pmsci = vk.PipelineMultisampleStateCreateInfo{
        .rasterization_samples = .{ .@"1_bit" = true },
        .sample_shading_enable = .false,
        .min_sample_shading = 1,
        .alpha_to_coverage_enable = .false,
        .alpha_to_one_enable = .false,
    };

    const pcbas = vk.PipelineColorBlendAttachmentState{
        .blend_enable = .false,
        .src_color_blend_factor = .one,
        .dst_color_blend_factor = .zero,
        .color_blend_op = .add,
        .src_alpha_blend_factor = .one,
        .dst_alpha_blend_factor = .zero,
        .alpha_blend_op = .add,
        .color_write_mask = .{ .r_bit = true, .g_bit = true, .b_bit = true, .a_bit = true },
    };

    const pcbsci = vk.PipelineColorBlendStateCreateInfo{
        .logic_op_enable = .false,
        .logic_op = .copy,
        .attachment_count = 1,
        .p_attachments = @ptrCast(&pcbas),
        .blend_constants = [_]f32{ 0, 0, 0, 0 },
    };

    const dynstate = [_]vk.DynamicState{ .viewport, .scissor };
    const pdsci = vk.PipelineDynamicStateCreateInfo{
        .flags = .{},
        .dynamic_state_count = dynstate.len,
        .p_dynamic_states = &dynstate,
    };

    const gpci = vk.GraphicsPipelineCreateInfo{
        .flags = .{},
        .stage_count = 2,
        .p_stages = &pssci,
        .p_vertex_input_state = &pvisci,
        .p_input_assembly_state = &piasci,
        .p_tessellation_state = null,
        .p_viewport_state = &pvsci,
        .p_rasterization_state = &prsci,
        .p_multisample_state = &pmsci,
        .p_depth_stencil_state = null,
        .p_color_blend_state = &pcbsci,
        .p_dynamic_state = &pdsci,
        .layout = layout,
        .render_pass = render_pass,
        .subpass = 0,
        .base_pipeline_handle = .null_handle,
        .base_pipeline_index = -1,
    };

    var pipeline: vk.Pipeline = undefined;
    _ = try gc.dev.createGraphicsPipelines(
        .null_handle,
        1,
        @ptrCast(&gpci),
        null,
        @ptrCast(&pipeline),
    );
    return pipeline;
}
