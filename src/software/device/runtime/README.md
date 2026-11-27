# Software shader runtime

`Program.compile` lowers common shader IR once into a `Program`. The program owns its bytecode, constants, interface and resource metadata, and execution modes; the source IR can be freed. Execution backends borrow the program and treat it as immutable. Soft uses the interpreter by default.

## Experimental JIT

```sh
zig build soft -Dsoft-jit=true
zig build test-soft -Dsoft-jit=true
```

The opt-in build links ZasmJit on 64-bit x86 and Arm targets on Linux, macOS, and Windows. `jit/Kernel.zig` validates and compiles a whole bytecode program before any invocation runs. The shader owns the executable memory; worker runtimes borrow the same entry point and keep separate register files. The first backend executes one active lane per native call, with no SIMD code generation.

The native subset is straight-line `copy`, 32-/64-bit integer add, subtract, multiply, AND, OR, and XOR, and a final `return_void`. Branches, floating-point arithmetic, resource accesses, derivatives, and barriers still run on the interpreter. The interpreter also handles code-generation or executable-memory failures and waves whose step budget is too short to run the whole native kernel.

## Shared bytecode contract

- Use `entry_pc` and `block_starts` to map bytecode instruction indices to native labels. Neither conditional nor unconditional branches require an IR block ID. A `branch` immediate indexes `Program.branches`; a `jump_edge` immediate indexes `Program.edges` directly.
- `Program.resolveEdge` checks the destination PC and copy-table bounds. An edge's copies are parallel assignments: read all source slots before writing any destination slot for the lanes taking the edge. `scratch_base` and `scratch_count` describe temporary storage for this.
- `RegisterFile` owns invocation storage and provides lane input/output helpers. Slots are 64-bit words laid out as `register_index * simd.lane_count + lane`; scratch uses the same layout. Constants are initialized for every lane. `resetInterfaces` clears only interface slots when reusing storage.
- `execution.zig` defines resource bindings for a run, the step budget, and wave outcomes. Keep per-backend state such as the interpreter's PCs and scheduling logic out of the shared program.

The bytecode and register layout are internal contracts, not a serialized format or a stable native calling ABI.
