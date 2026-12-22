cmake_minimum_required(VERSION 3.16)
project(fleetbench_stl_cord LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(BUILD_SHARED_LIBS OFF)
set(FETCHCONTENT_FULLY_DISCONNECTED ON)
set(ABSL_PROPAGATE_CXX_STD ON)
set(BENCHMARK_ENABLE_TESTING OFF)
set(BENCHMARK_ENABLE_INSTALL OFF)
set(BENCHMARK_ENABLE_GTEST_TESTS OFF)

add_subdirectory("${SOURCE_CACHE}/abseil-cpp" absl EXCLUDE_FROM_ALL)
add_subdirectory("${SOURCE_CACHE}/benchmark" benchmark EXCLUDE_FROM_ALL)

set(FLEETBENCH "${SOURCE_CACHE}/fleetbench")
set(STL "${FLEETBENCH}/fleetbench/stl")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${STL}/cord_benchmark.cc")
file(READ "${STL}/cord_benchmark.cc" cord_source)
set(setup "  auto cords = benchmark_setup();\n")
string(FIND "${cord_source}" "${setup}" setup_offset)
if(setup_offset EQUAL -1)
  message(FATAL_ERROR "FleetBench Cord setup hook did not match the pinned source")
endif()
string(REPLACE "${setup}" "${setup}  PrepareCordRoi(benchmark_code, cords);\n" cord_source "${cord_source}")
file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/cord_benchmark.cc"
  "#include \"cord_roi.h\"\n${cord_source}")

add_executable(fleetbench-stl-cord driver.cc "${CMAKE_CURRENT_BINARY_DIR}/cord_benchmark.cc"
  "${STL}/generated_cord_benchmarks.cc" "${FLEETBENCH}/fleetbench/dynamic_registrar.cc")
target_include_directories(fleetbench-stl-cord PRIVATE
  "${FLEETBENCH}" "${CMAKE_CURRENT_SOURCE_DIR}" "${CMAKE_CURRENT_SOURCE_DIR}/..")
target_link_libraries(fleetbench-stl-cord PRIVATE benchmark::benchmark absl::cord absl::random_random)
target_link_options(fleetbench-stl-cord PRIVATE -Wl,--wrap=clock_gettime)
