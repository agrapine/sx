# The C and C++ drivers of the codec benchmark: upb, with and without its
# fast-table decoder, and the protobuf C++ runtime.
#   cmake -S bench/grpc/codec -B <build> -DPROTOBUF_PREFIX=<install> -DPROTOBUF_SRC=<source>
cmake_minimum_required(VERSION 3.20)
project(codec C CXX)

set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 17)
set(PROTOBUF_PREFIX "" CACHE PATH "Install prefix of protobuf")
set(PROTOBUF_SRC "" CACHE PATH "Source tree of the same protobuf release")
list(APPEND CMAKE_PREFIX_PATH ${PROTOBUF_PREFIX})
find_package(protobuf CONFIG REQUIRED)
find_package(utf8_range CONFIG REQUIRED)

set(PROTO_DIR ${CMAKE_CURRENT_SOURCE_DIR}/../proto)
set(GEN ${CMAKE_CURRENT_BINARY_DIR}/gen)
file(MAKE_DIRECTORY ${GEN})
add_custom_command(
  OUTPUT ${GEN}/bench.upb.h ${GEN}/bench.upb_minitable.h ${GEN}/bench.upb_minitable.c
         ${GEN}/bench.pb.h ${GEN}/bench.pb.cc
  COMMAND ${PROTOBUF_PREFIX}/bin/protoc -I ${PROTO_DIR}
          --plugin=protoc-gen-upb=${PROTOBUF_PREFIX}/bin/protoc-gen-upb --upb_out=${GEN}
          --plugin=protoc-gen-upb_minitable=${PROTOBUF_PREFIX}/bin/protoc-gen-upb_minitable
          --upb_minitable_out=${GEN} --cpp_out=${GEN} ${PROTO_DIR}/bench.proto
  DEPENDS ${PROTO_DIR}/bench.proto)

set(protobuf_SOURCE_DIR ${PROTOBUF_SRC})
include(${PROTOBUF_SRC}/src/file_lists.cmake)
file(GLOB upb_fast_srcs ${PROTOBUF_SRC}/upb/wire/decode_fast/*.c)
set(upb_bootstrap ${PROTOBUF_SRC}/upb/reflection/cmake)

foreach(variant upb upb-fasttable)
  add_executable(codec-${variant} upb/main.c ${GEN}/bench.upb_minitable.c
                 ${libupb_srcs} ${upb_fast_srcs}
                 ${upb_bootstrap}/google/protobuf/descriptor.upb_minitable.c
                 ${upb_bootstrap}/google/protobuf/json_enumvalue_options.upb_minitable.c)
  target_include_directories(codec-${variant} PRIVATE ${GEN} ${PROTOBUF_SRC} ${upb_bootstrap}
                             ${PROTOBUF_SRC}/third_party/utf8_range)
  target_link_libraries(codec-${variant} PRIVATE utf8_range::utf8_range)
endforeach()
target_compile_definitions(codec-upb-fasttable PRIVATE UPB_ENABLE_FASTTABLE [[IMPL="upb-fasttable"]])

add_executable(codec-protobuf-cpp cpp/main.cc ${GEN}/bench.pb.cc)
target_include_directories(codec-protobuf-cpp PRIVATE ${GEN})
target_link_libraries(codec-protobuf-cpp PRIVATE protobuf::libprotobuf)
