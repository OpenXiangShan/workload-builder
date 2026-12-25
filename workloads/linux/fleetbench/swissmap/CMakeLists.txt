cmake_minimum_required(VERSION 3.16)
project(fleetbench_swissmap LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(FETCHCONTENT_FULLY_DISCONNECTED ON)
set(ABSL_PROPAGATE_CXX_STD ON)
set(BUILD_SHARED_LIBS OFF)
set(BENCHMARK_ENABLE_TESTING OFF)
set(BENCHMARK_ENABLE_INSTALL OFF)
set(BENCHMARK_ENABLE_GTEST_TESTS OFF)

add_subdirectory("${SOURCE_CACHE}/abseil-cpp" absl EXCLUDE_FROM_ALL)
add_subdirectory("${SOURCE_CACHE}/benchmark" benchmark EXCLUDE_FROM_ALL)

set(swissmap "${SOURCE_CACHE}/fleetbench/fleetbench/swissmap")
add_executable(fleetbench-swissmap driver.cc
  "${swissmap}/hot_swissmap_benchmark.cc"
  "${swissmap}/cold_swissmap_benchmark.cc")
target_compile_definitions(fleetbench-swissmap PRIVATE FLEETBENCH_FIXED_BATCHES)
target_include_directories(fleetbench-swissmap PRIVATE
  . "${SOURCE_CACHE}/fleetbench" "${CMAKE_CURRENT_SOURCE_DIR}/..")
target_link_libraries(fleetbench-swissmap PRIVATE
  benchmark::benchmark absl::flat_hash_map absl::flat_hash_set absl::random_distributions)
