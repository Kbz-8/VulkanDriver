//! Copied file from MercureISS
//! This protocol will change when ISA will be proven working
//! and an RTL version of ArianeGPU will be made

const std = @import("std");

pub const default_socket_path = "/tmp/mercure_iss.sock";

pub const protocol_magic: u32 = 0x4D52_4355;
pub const command_magic: u32 = 0x4D43_4D44;

pub const protocol_version: u16 = 1;
pub const queue_ring_capacity: u32 = 64;
pub const queue_shutdown_sequence: u64 = std.math.maxInt(u64);

/// Gen1-Mercure Global memory uses 32-bit unsigned byte addresses.
pub const max_vram_size: u64 = 1 << 32;

pub const PacketType = enum(u16) {
    hello = 1,
    /// Payload: MapVramRequest + 1 SCM_RIGHTS shared-memory FD.
    map_vram = 2,
    unmap_vram = 3,
    /// Payload: WorkExecutionRequest followed by inline command stream bytes.
    work_execution = 4,
    /// Payload: QueueSetupRequest + 1 SCM_RIGHTS shared-memory FD.
    /// Switches this socket from RPC mode to full-duplex doorbell/completion mode.
    queue_setup = 5,
    shutdown = 6,
};

pub const Status = enum(i32) {
    ok = 0,
    bad_message = 1,
    unsupported_version = 2,
    unsupported_packet = 3,
    out_of_memory = 4,
    invalid_session = 5,
    vram_not_mapped = 6,
    vram_already_mapped = 7,
    map_memory_failed = 8,
    invalid_argument = 9,
    missing_fd = 10,

    // Architectural & simulator faults (1:1 with decode.Fault)
    fault_illegal_instruction = 100,
    fault_invalid_register_encoding = 101,
    fault_invalid_system_value_id = 102,
    fault_invalid_instruction_fetch = 103,
    fault_misaligned_memory_access = 104,
    fault_out_of_bounds_memory_access = 105,
    fault_non_uniform_barrier = 106,
    fault_barrier_mismatch = 107,
    fault_barrier_deadlock = 108,
    fault_shared_memory_data_race = 109,
    fault_step_limit_exceeded = 110,
};

pub const MessageHeader = extern struct {
    magic: u32 = protocol_magic,
    version: u16 = protocol_version,
    type: u16,
    sequence: u64,
    payload_size: u64,
};

pub const Result = extern struct {
    status: Status,
    reserved: u32 = 0,
};

pub const ResultReply = extern struct {
    result: Result,
};

pub const HelloRequest = extern struct {
    host_protocol_version: u32,
    reserved: u32 = 0,
};

pub const HelloReply = extern struct {
    result: Result,
    device_protocol_version: u32,
    wave_width: u32,
    max_vram_size: u64,
    session_id: u64,
};

/// Sent via sendmsg with 1 SCM_RIGHTS FD backing the contiguous VRAM arena.
pub const MapVramRequest = extern struct {
    vram_size: u64,
};

/// Followed immediately by `command_buffer_size` serialized command bytes.
pub const WorkExecutionRequest = extern struct {
    cmd_count: u64,
    command_buffer_size: u64,
};

/// Sent on a peer queue connection via sendmsg with 1 SCM_RIGHTS FD backing QueueShared
/// (plus optional trailing staging area for serialized command buffers).
pub const QueueSetupRequest = extern struct {
    session_id: u64,
    ring_size: u64,
    ring_capacity: u32,
    reserved: u32 = 0,
};

pub const CommandSource = enum(u32) {
    /// `command_offset` is a byte offset into the queue's mapped ring SHM (>= @sizeOf(QueueShared)).
    ring_shm = 0,
    /// `command_offset` is a 32-bit GPU VA inside the session's mapped VRAM SHM.
    vram = 1,
};

pub const QueueSubmission = extern struct {
    sequence: u64,
    command_offset: u64,
    command_size: u64,
    command_count: u64,
    command_source: u32 = @backingInt(CommandSource.ring_shm),
    reserved: u32 = 0,
};

pub const QueueShared = extern struct {
    /// Host-written producer timeline on its own 64-byte cache line.
    producer_sequence: u64 = 0,
    producer_padding: [56]u8 = @splat(0),

    /// Daemon-written completion timeline on its own 64-byte cache line.
    completed_sequence: u64 = 0,
    completion_padding: [56]u8 = @splat(0),

    submissions: [queue_ring_capacity]QueueSubmission = std.mem.zeroes([queue_ring_capacity]QueueSubmission),
};

pub const QueueDoorbell = extern struct {
    sequence: u64,
};

pub const QueueCompletion = extern struct {
    sequence: u64,
    status: Status,
    reserved: u32 = 0,
};

pub const CmdType = enum(u16) {
    copy_buffer = 0,
    fill_buffer = 1,
    update_buffer = 2,
    dispatch = 3,
};

pub const CmdHeader = extern struct {
    magic: u32 = command_magic,
    type: u16,
    reserved: u16 = 0,
};

pub const CmdCopyBuffer = extern struct {
    src_addr: u32,
    dst_addr: u32,
    size: u32,
    reserved: u32 = 0,
};

pub const CmdFillBuffer = extern struct {
    dst_addr: u32,
    size: u32,
    data: u32,
    reserved: u32 = 0,
};

/// Followed immediately in the command stream by `size` inline bytes.
pub const CmdUpdateBuffer = extern struct {
    dst_addr: u32,
    size: u32,
};

pub const CmdDispatch = extern struct {
    /// 32-bit GPU VA of compiled Gen1-Mercure shader words in VRAM (8-byte aligned).
    program_addr: u32,
    /// Number of 64-bit instructions (`program_inst_count * 8` bytes).
    program_inst_count: u32,
    /// 32-bit GPU VA of Constant memory in VRAM (dispatch ABI: descriptors + push constants).
    constant_addr: u32,
    /// Size of Constant memory in bytes.
    constant_size: u32,
    /// Local Data Share (Shared memory) size in bytes per workgroup.
    shared_mem_bytes: u32,
    /// Reserved for future dispatch flags; must be 0.
    flags: u32 = 0,
    /// Workgroup dimensions (local_size_x, local_size_y, local_size_z).
    workgroup_size: [3]u32,
    /// Grid dimensions (group_count_x, group_count_y, group_count_z).
    num_workgroups: [3]u32,
};

comptime {
    std.debug.assert(@sizeOf(MessageHeader) == 24);
    std.debug.assert(@sizeOf(Result) == 8);
    std.debug.assert(@sizeOf(ResultReply) == 8);
    std.debug.assert(@sizeOf(HelloRequest) == 8);
    std.debug.assert(@sizeOf(HelloReply) == 32);
    std.debug.assert(@sizeOf(MapVramRequest) == 8);
    std.debug.assert(@sizeOf(WorkExecutionRequest) == 16);
    std.debug.assert(@sizeOf(QueueSetupRequest) == 24);
    std.debug.assert(@sizeOf(QueueSubmission) == 40);
    std.debug.assert(@offsetOf(QueueShared, "producer_sequence") == 0);
    std.debug.assert(@offsetOf(QueueShared, "completed_sequence") == 64);
    std.debug.assert(@offsetOf(QueueShared, "submissions") == 128);
    std.debug.assert(@sizeOf(QueueShared) == 128 + queue_ring_capacity * 40);
    std.debug.assert(@sizeOf(QueueDoorbell) == 8);
    std.debug.assert(@sizeOf(QueueCompletion) == 16);
    std.debug.assert(@sizeOf(CmdHeader) == 8);
    std.debug.assert(@sizeOf(CmdCopyBuffer) == 16);
    std.debug.assert(@sizeOf(CmdFillBuffer) == 16);
    std.debug.assert(@sizeOf(CmdUpdateBuffer) == 8);
    std.debug.assert(@sizeOf(CmdDispatch) == 48);
}
