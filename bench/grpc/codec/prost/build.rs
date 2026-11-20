fn main() {
    prost_build::compile_protos(&["../../proto/bench.proto"], &["../../proto"]).unwrap();
}
