cmake_minimum_required(VERSION 3.16)
project(fleetbench_proto LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(BUILD_SHARED_LIBS OFF)
set(FETCHCONTENT_FULLY_DISCONNECTED ON)
set(ABSL_PROPAGATE_CXX_STD ON)
set(protobuf_BUILD_TESTS OFF)
set(protobuf_INSTALL OFF)
set(utf8_range_ENABLE_INSTALL OFF CACHE BOOL "" FORCE)
set(protobuf_BUILD_SHARED_LIBS OFF)
set(protobuf_LOCAL_DEPENDENCIES_ONLY ON)
set(protobuf_WITH_ZLIB OFF)

if(NOT HOST_PROTOC)
  message(FATAL_ERROR "HOST_PROTOC is required when cross-compiling Fleetbench proto")
endif()

add_subdirectory("${SOURCE_CACHE}/abseil-cpp" absl EXCLUDE_FROM_ALL)
if(CMAKE_CROSSCOMPILING)
  set(protobuf_BUILD_PROTOC_BINARIES OFF)
  set(protobuf_BUILD_LIBPROTOC OFF)
endif()
add_subdirectory("${SOURCE_CACHE}/protobuf" protobuf EXCLUDE_FROM_ALL)
if(NOT CMAKE_CROSSCOMPILING)
  return()
endif()

set(BENCHMARK_ENABLE_TESTING OFF)
set(BENCHMARK_ENABLE_INSTALL OFF)
set(BENCHMARK_ENABLE_GTEST_TESTS OFF)
add_subdirectory("${SOURCE_CACHE}/benchmark" benchmark EXCLUDE_FROM_ALL)

set(FLEETBENCH "${SOURCE_CACHE}/fleetbench")
set(PROTO_DIR "${FLEETBENCH}/fleetbench/proto")
set(GENERATED "${CMAKE_CURRENT_BINARY_DIR}/generated")
file(GLOB schemas CONFIGURE_DEPENDS "${PROTO_DIR}/*.proto")
file(GLOB access_sources CONFIGURE_DEPENDS "${PROTO_DIR}/access_message*.cc")
list(LENGTH schemas schema_count)
list(LENGTH access_sources access_count)
if(NOT schema_count EQUAL 20 OR NOT access_count EQUAL 20)
  message(FATAL_ERROR "Expected twenty Fleetbench message schemas and access drivers")
endif()
foreach(schema IN LISTS schemas)
  get_filename_component(name "${schema}" NAME_WE)
  set(output "${GENERATED}/fleetbench/proto/${name}")
  add_custom_command(
    OUTPUT "${output}.pb.cc" "${output}.pb.h"
    COMMAND "${CMAKE_COMMAND}" -E make_directory "${GENERATED}"
    COMMAND "${HOST_PROTOC}" "--proto_path=${FLEETBENCH}" "--cpp_out=${GENERATED}" "${schema}"
    DEPENDS "${HOST_PROTOC}" ${schemas}
    VERBATIM)
  list(APPEND protobuf_outputs "${output}.pb.cc" "${output}.pb.h")
endforeach()

set(verify_calls)
foreach(id RANGE 0 19)
  string(APPEND VERIFY_INCLUDES "#include \"fleetbench/proto/access_message${id}.h\"\n")
  list(APPEND verify_calls "VerifyMessage(fleetbench::proto::Message${id}_Set_1, &seed, verified_bytes)")
endforeach()
list(JOIN verify_calls " &&\n         " VERIFY_CALLS)
configure_file(verify_messages.inc.in verify_messages.inc @ONLY)

add_executable(fleetbench-proto driver.cc
  "${PROTO_DIR}/benchmark.cc" "${PROTO_DIR}/lifecycle.cc"
  "${FLEETBENCH}/fleetbench/dynamic_registrar.cc"
  "${FLEETBENCH}/fleetbench/productivity_reporter.cc"
  ${access_sources} ${protobuf_outputs})
target_include_directories(fleetbench-proto PRIVATE
  "${FLEETBENCH}" "${GENERATED}" "${CMAKE_CURRENT_BINARY_DIR}"
  "${CMAKE_CURRENT_SOURCE_DIR}/..")
target_link_libraries(fleetbench-proto PRIVATE protobuf::libprotobuf benchmark::benchmark
  absl::cord absl::check)
