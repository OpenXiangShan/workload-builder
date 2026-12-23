cmake_minimum_required(VERSION 3.16)
project(fleetbench_tcmalloc LANGUAGES C CXX ASM)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(ABSL_PROPAGATE_CXX_STD ON)
set(ABSL_ENABLE_INSTALL OFF)
set(BENCHMARK_ENABLE_TESTING OFF)
set(BENCHMARK_ENABLE_INSTALL OFF)
set(BENCHMARK_ENABLE_GTEST_TESTS OFF)
set(HAVE_STD_REGEX ON CACHE BOOL "")
set(HAVE_GNU_POSIX_REGEX OFF CACHE BOOL "")
set(HAVE_POSIX_REGEX ON CACHE BOOL "")
set(HAVE_STEADY_CLOCK ON CACHE BOOL "")
set(HAVE_PTHREAD_AFFINITY ON CACHE BOOL "")

add_subdirectory("${SOURCE_CACHE}/abseil-cpp" absl EXCLUDE_FROM_ALL)
add_subdirectory("${SOURCE_CACHE}/benchmark" benchmark EXCLUDE_FROM_ALL)

set(tc "${SOURCE_CACHE}/tcmalloc")
set(fb "${SOURCE_CACHE}/fleetbench")

# Source closure of Bazel's tcmalloc and common_8k_pages, plus MallocExtension.
set(core_sources
  alloc_at_least allocation_sample allocation_sampling arena background
  central_freelist common cpu_cache deallocation_profiler error_reporting
  experiment experimental_pow2_size_class global_stats guarded_page_allocator
  huge_address_map huge_allocator huge_cache huge_page_aware_allocator
  legacy_size_classes malloc_extension malloc_hook malloc_tracing_extension
  page_allocator page_allocator_interface pagemap parameters peak_heap_tracker
  reuse_size_classes_v2 sampler segv_handler size_classes sizemap span
  stack_trace_table static_vars stats tcmalloc thread_cache transfer_cache)
set(internal_sources
  affinity allocation_guard cache_topology environment hook_list logging
  memory_stats memory_tag mincore numa page_size pageflags percpu percpu_rseq_unsupported
  proc_maps residency sysinfo system_allocator util)
foreach(source IN LISTS core_sources)
  list(APPEND allocator_sources "${tc}/tcmalloc/${source}.cc")
endforeach()
foreach(source IN LISTS internal_sources)
  list(APPEND allocator_sources "${tc}/tcmalloc/internal/${source}.cc")
endforeach()
list(APPEND allocator_sources "${tc}/tcmalloc/internal/percpu_rseq_asm.S"
  "${tc}/tcmalloc/selsan/selsan.cc")

add_library(allocator OBJECT ${allocator_sources})
target_include_directories(allocator PUBLIC "${tc}")
target_compile_definitions(allocator PUBLIC TCMALLOC_INTERNAL_8K_PAGES)
target_compile_options(allocator PUBLIC -fno-builtin-malloc -fno-builtin-calloc
  -fno-builtin-realloc -fno-builtin-free)
target_link_libraries(allocator PUBLIC absl::base absl::check
  absl::flags absl::flat_hash_map absl::log absl::stacktrace absl::str_format
  absl::symbolize absl::statusor absl::synchronization absl::time)

add_library(empirical OBJECT driver.cc
  "${fb}/fleetbench/tcmalloc/empirical.cc" "${fb}/fleetbench/common/common.cc"
  "${fb}/fleetbench/dynamic_registrar.cc")
target_include_directories(empirical PRIVATE
  "${fb}" "${tc}" "${CMAKE_CURRENT_SOURCE_DIR}/..")
target_compile_definitions(empirical PRIVATE TCMALLOC_INTERNAL_8K_PAGES)
target_link_libraries(empirical PUBLIC benchmark::benchmark absl::flags
  absl::check absl::log absl::flat_hash_map absl::random_distributions absl::strings
  absl::synchronization)

add_executable(fleetbench-tcmalloc)
target_link_libraries(fleetbench-tcmalloc PRIVATE allocator empirical atomic)
target_link_options(fleetbench-tcmalloc PRIVATE -static)
