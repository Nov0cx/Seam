# Seam examples

Small programs that show the language and its standard modules. They are written for C programmers: the comments compare Seam with C where that helps.

Run each example from the repository root, so that the compiler finds the standard modules in `modules/`:

```
seam run examples/01_basics/hello.sm
```

The files in a folder build on each other. Read the folders in order. A folder with its own modules has them in `modules/`, next to the programs.

## 01_basics

| File | Shows |
|---|---|
| `hello.sm` | A first program: a struct, procedures, an array, a loop, `defer` |
| `variables_and_types.sm` | Declarations, integer and float types, casts, constants |
| `control_flow.sm` | `if`, `for`, switch, `ifx`, `break`, `continue`, `defer` |
| `structs_and_pointers.sm` | Structs, field defaults, pointers, pointer arithmetic |
| `enums_and_unions.sm` | Enums, flag enums, unions, a tagged union |
| `arrays_and_slices.sm` | Fixed arrays, slices, dynamic arrays |
| `strings.sm` | Strings as byte slices, building, formatting, UTF-8 basics |

## 02_procedures

| File | Shows |
|---|---|
| `procedures.sm` | More than one result, named and default arguments, procedure values |
| `overloading.sm` | Overloaded procedures |
| `variadics_and_any.sm` | Variadic procedures, the spread operator, the `Any` type |
| `operators.sm` | Operator overloading |
| `inlining_and_hints.sm` | Forced inlining, tail calls, branch and cold hints |

## 03_types

| File | Shows |
|---|---|
| `distinct_types.sm` | Type aliases and distinct types |
| `using.sm` | `using`: struct composition without inheritance |
| `relative_pointers.sm` | Relative pointers for data that moves |
| `layout.sm` | `sizeOf`, `alignOf`, `offsetOf`, padding, compile-time checks |
| `type_info.sm` | Reflection: `typeInfo`, `Type` values, a generic value printer |
| `struct_of_arrays.sm` | The SOA module |

## 04_memory

| File | Shows |
|---|---|
| `context.sm` | The implicit context and `push_context` |
| `allocators.sm` | `alloc`, `free`, `new`, `newArray`, `context.Allocator` |
| `arena.sm` | Arenas: free everything at one time |
| `virtual_arena.sm` | An arena in reserved address space that grows in place |
| `temp_storage.sm` | Temporary memory per thread |
| `leak_tracking.sm` | The tracking allocator finds a leak |
| `custom_allocator.sm` | A pool allocator |
| `no_copy.sm` | `#no_copy` structs and `move` |

## 05_errors

| File | Shows |
|---|---|
| `error_values.sm` | Errors as values: `or_return`, `or_else`, `or_break`, `errdefer` |
| `assert_and_log.sm` | `assert`, `#assert`, the logger of the context |
| `caller_location.sm` | `#caller_location` for errors at the call site |

## 06_generics

| File | Shows |
|---|---|
| `polymorphic_procedures.sm` | `$T` parameters, procedures and lists of types as parameters |
| `polymorphic_structs.sm` | Structs with type and value parameters |
| `modify.sm` | `#modify`: check or change the type parameters of a call |

## 07_interfaces

Interfaces (`.smi`) and impls (`.sm`), bound at the import. The modules `Canvas` and `Painter` are in `modules/`.

| File | Shows |
|---|---|
| `basic_binding.sm` | Import an interface with an impl |
| `interface_parameters.sm` | Interface parameters, two instances side by side |
| `generic_over_instances.sm` | Procedures that take an instance (`$C: Canvas`) |
| `capabilities.sm` | OS services as interfaces: the same code on the OS and in memory |

## 08_advanced_interfaces

| File | Shows |
|---|---|
| `forward.sm` | A wrapper impl with `#forward` |
| `generated_interface.sm` | An interface made at compile time from a spec |
| `export_instance.sm`, `synth_caller.c` | `#export_instance`: a C library with a header from an instance |
| `plugin.sm` | `#plugin`: an impl in a shared library, loaded and changed at run time |

Build `export_instance.sm` and `plugin.sm` with `seam build`; the commands are at the top of each file.

## 09_metaprogramming

| File | Shows |
|---|---|
| `compile_time_run.sm` | `#run`, `#compile_time`, `#assert` |
| `static_if.sm` | `#if`, `OS`, `#exists`, `#compiles` |
| `notes.sm` | `@notes` read with reflection |
| `insert.sm` | `#insert` of strings and code, `#code`, `#unquote` |
| `macros.sm` | `#expand` macros, `Code` parameters, trailing blocks, backticks, `#caller_scope` |
| `for_expansion.sm` | `for` over your own types |
| `code_trees.sm` | Read and rewrite syntax trees, `TypedCode` |

## 10_build

A build metaprogram (`Build.sm`) that builds `src/app.sm`: command-line arguments, workspaces, the message loop, a build policy, and conformance tests that run for each impl of an interface.

```
seam build examples/10_build/Build.sm - queue=List
seam build examples/10_build/Build.sm - test
```

## 11_c_interop

| File | Shows |
|---|---|
| `calling_c.sm` | `#foreign`, `#system_library`, C strings, `#c_variadic` |
| `callbacks.sm` | `#c_call`, `qsort`, `push_context` in a callback |
| `c_structs.sm` | C layout, `#c_layout`, `#bits` |
| `c_bindings.sm`, `audio_api.h` | `CBindings`: load a C header at compile time with `#insert #run` |
| `c_bindings_build.sm` | `CBindings` in `Build.sm`: CLI toggles (`regen`, `clang-pp`, `no-verify`), per-OS files, `#if OS` dispatcher, `clang` layout asserts |
| `export_library.sm`, `stats_caller.c` | `#export` and `-build-mode dll` |

## 12_concurrency

| File | Shows |
|---|---|
| `threads.sm` | Threads, the context of a thread, `#thread_local` |
| `atomics.sm` | Atomic operations, memory orders, a spin lock |
| `synchronization.sm` | Mutex, condition variable, semaphore, once |
| `worker_pool.sm` | A pool of worker threads with a job queue |

## 13_simd

| File | Shows |
|---|---|
| `vectors.sm` | `#simd` types, operators, swizzles, masks |
| `array_processing.sm` | SIMD loops over arrays |
| `cpu_features.sm` | `SimdX86`, `#target_features`, dispatch at run time |

## 14_modules

| File | Shows |
|---|---|
| `strings.sm` | The Strings module |
| `utf8.sm` | UTF-8 code points |
| `hash_map.sm` | The HashMap module |
| `bits.sm` | The Bits module: bit counts of integers |
| `math.sm` | Vectors, matrices, quaternions |
| `solver.sm` | The Solver module: dense and sparse linear solvers, eigenvalues and nonlinear least squares |
| `shader.sm` | The Shader module: vertex, fragment and compute shaders in Seam, emitted as SPIR-V, HLSL and GLSL |
| `command_line.sm` | The arguments of the process, command-line parsing from a struct |
| `files.sm` | The FileSystem module |
| `ini.sm` | The INI module: read and write configuration text |
| `xml.sm` | The XML module: parse, query, stream and write XML 1.0 documents |
| `regex.sm` | The Regex module: search, groups, iteration, replacement, Unicode, backtracking and compile-time expressions |
| `json.sm` | The JSON module: parse, query, change and write JSON, and map it to structs |
| `image.sm` | The Image module: probe, encode and decode images |
| `font.sm` | The Font module: encode and load `.smf` fonts, measure text, rasterize bitmaps and SDFs |
| `model.sm` | The Model module: load a 3D scene, compute tangents, split a curved surface into triangles, sample an animation and write the scene in another format |
| `time_random_process.sm` | Clock, Random, Process |
| `network.sm` | TCP with the Net module, on the OS and in memory |
| `window.sm` | Low-level OS window with event iteration and pixel blit |
| `vulkan.sm` | Dynamic Vulkan 1.4 bindings, instance creation, and GPU enumeration |
| `opengl.sm` | Dynamic OpenGL 4.6 bindings, procedure loading, and WGL context query |
| `directx.sm` | Dynamic DirectX (DXGI, D3D12, D3DCompiler) bindings, adapter enumeration, and HLSL compilation |

## 15_programs

| File | Shows |
|---|---|
| `word_count.sm` | Word frequencies of the files in a directory |
| `ascii_raytracer.sm` | A ray tracer with ASCII output |
| `ui.sm` | The UI module: immediate mode widgets from struct notes, `FontHost` (glyph atlas, shaping, fallback) and Unicode bidirectional text |
| `ui_editor.sm` | The UI module in a window, drawn with Vulkan: docked panels, node graph, timeline, curve editor, profiler |
| `vulkan.sm` | A triangle with Vulkan 1.3: swapchain, pipeline, vertex buffer and push constants |
