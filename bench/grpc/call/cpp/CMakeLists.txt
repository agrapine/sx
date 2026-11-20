# The gRPC C++ server of the call benchmark.
#   cmake -S bench/grpc/call/cpp -B <build> -DGRPC_PREFIX=<install>
cmake_minimum_required(VERSION 3.20)
project(server_cpp CXX)

set(CMAKE_CXX_STANDARD 17)
set(GRPC_PREFIX "" CACHE PATH "Install prefix of gRPC")
list(APPEND CMAKE_PREFIX_PATH ${GRPC_PREFIX})
find_package(protobuf CONFIG REQUIRED)
find_package(gRPC CONFIG REQUIRED)

set(PROTO_DIR ${CMAKE_CURRENT_SOURCE_DIR}/../../proto)
set(GEN ${CMAKE_CURRENT_BINARY_DIR}/gen)
file(MAKE_DIRECTORY ${GEN})
add_custom_command(
  OUTPUT ${GEN}/bench.pb.h ${GEN}/bench.pb.cc ${GEN}/bench.grpc.pb.h ${GEN}/bench.grpc.pb.cc
  COMMAND ${GRPC_PREFIX}/bin/protoc -I ${PROTO_DIR} --cpp_out=${GEN} --grpc_out=${GEN}
          --plugin=protoc-gen-grpc=${GRPC_PREFIX}/bin/grpc_cpp_plugin ${PROTO_DIR}/bench.proto
  DEPENDS ${PROTO_DIR}/bench.proto)

add_executable(server-cpp main.cc ${GEN}/bench.pb.cc ${GEN}/bench.grpc.pb.cc)
target_include_directories(server-cpp PRIVATE ${GEN})
target_link_libraries(server-cpp PRIVATE gRPC::grpc++ protobuf::libprotobuf)
