// Serves bench.Bench with gRPC C++, through its completion-queue API
// (--api cq) or through its callback API (--api callback). Unary answers the
// message it receives. Stream answers each message it receives with that
// message.

#include <sched.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#include <grpcpp/grpcpp.h>

#include "bench.grpc.pb.h"

namespace {

using bench::Small;

class CallbackService final : public bench::Bench::CallbackService {
  grpc::ServerUnaryReactor* Unary(grpc::CallbackServerContext* ctx, const Small* request,
                                  Small* response) override {
    *response = *request;
    grpc::ServerUnaryReactor* reactor = ctx->DefaultReactor();
    reactor->Finish(grpc::Status::OK);
    return reactor;
  }

  grpc::ServerBidiReactor<Small, Small>* Stream(grpc::CallbackServerContext*) override {
    class Echo final : public grpc::ServerBidiReactor<Small, Small> {
     public:
      Echo() { StartRead(&message_); }
      void OnReadDone(bool ok) override {
        if (ok) {
          StartWrite(&message_);
        } else {
          Finish(grpc::Status::OK);
        }
      }
      void OnWriteDone(bool ok) override {
        if (ok) {
          StartRead(&message_);
        } else {
          Finish(grpc::Status::OK);
        }
      }
      void OnDone() override { delete this; }

     private:
      Small message_;
    };
    return new Echo;
  }
};

// One call of the completion-queue server. Its address is the tag of each
// operation it starts, and it requests a new call when one ends.
class Call {
 public:
  virtual ~Call() = default;
  virtual void Proceed(bool ok) = 0;
};

class UnaryCall final : public Call {
 public:
  UnaryCall(bench::Bench::AsyncService* service, grpc::ServerCompletionQueue* cq)
      : service_(service), cq_(cq) {
    Request();
  }

  void Proceed(bool ok) override {
    if (finishing_ || !ok) {
      Request();
      return;
    }
    finishing_ = true;
    writer_->Finish(request_, grpc::Status::OK, this);
  }

 private:
  void Request() {
    finishing_ = false;
    ctx_ = std::make_unique<grpc::ServerContext>();
    writer_ = std::make_unique<grpc::ServerAsyncResponseWriter<Small>>(ctx_.get());
    service_->RequestUnary(ctx_.get(), &request_, writer_.get(), cq_, cq_, this);
  }

  bench::Bench::AsyncService* service_;
  grpc::ServerCompletionQueue* cq_;
  std::unique_ptr<grpc::ServerContext> ctx_;
  std::unique_ptr<grpc::ServerAsyncResponseWriter<Small>> writer_;
  Small request_;
  bool finishing_ = false;
};

class StreamCall final : public Call {
 public:
  StreamCall(bench::Bench::AsyncService* service, grpc::ServerCompletionQueue* cq)
      : service_(service), cq_(cq) {
    Request();
  }

  void Proceed(bool ok) override {
    switch (state_) {
      case State::kRequested:
        if (!ok) return Request();
        state_ = State::kReading;
        stream_->Read(&message_, this);
        break;
      case State::kReading:
        if (ok) {
          state_ = State::kWriting;
          stream_->Write(message_, this);
        } else {
          state_ = State::kFinishing;
          stream_->Finish(grpc::Status::OK, this);
        }
        break;
      case State::kWriting:
        if (ok) {
          state_ = State::kReading;
          stream_->Read(&message_, this);
        } else {
          state_ = State::kFinishing;
          stream_->Finish(grpc::Status::OK, this);
        }
        break;
      case State::kFinishing:
        Request();
        break;
    }
  }

 private:
  enum class State { kRequested, kReading, kWriting, kFinishing };

  void Request() {
    state_ = State::kRequested;
    ctx_ = std::make_unique<grpc::ServerContext>();
    stream_ = std::make_unique<grpc::ServerAsyncReaderWriter<Small, Small>>(ctx_.get());
    service_->RequestStream(ctx_.get(), stream_.get(), cq_, cq_, this);
  }

  bench::Bench::AsyncService* service_;
  grpc::ServerCompletionQueue* cq_;
  std::unique_ptr<grpc::ServerContext> ctx_;
  std::unique_ptr<grpc::ServerAsyncReaderWriter<Small, Small>> stream_;
  Small message_;
  State state_ = State::kRequested;
};

// Calls of each method that each completion queue keeps requested.
constexpr int kCallsPerQueue = 256;

std::string ReadFile(const char* path) {
  std::ifstream f(path, std::ios::binary);
  if (!f) {
    std::perror(path);
    std::exit(1);
  }
  return std::string((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
}

int AffinityCores() {
  cpu_set_t set;
  if (sched_getaffinity(0, sizeof set, &set) != 0) {
    std::perror("sched_getaffinity");
    std::exit(1);
  }
  return CPU_COUNT(&set);
}

[[noreturn]] void Usage() {
  std::fprintf(stderr,
               "usage: server-cpp --api cq|callback [--addr host:port] [--threads n] "
               "[--tls-cert pem --tls-key pem]\n");
  std::exit(2);
}

}  // namespace

int main(int argc, char** argv) {
  std::string api;
  std::string addr = "127.0.0.1:50051";
  const char* cert = nullptr;
  const char* key = nullptr;
  int threads = AffinityCores();
  for (int i = 1; i + 1 < argc; i += 2) {
    if (!std::strcmp(argv[i], "--api")) {
      api = argv[i + 1];
    } else if (!std::strcmp(argv[i], "--addr")) {
      addr = argv[i + 1];
    } else if (!std::strcmp(argv[i], "--threads")) {
      threads = std::atoi(argv[i + 1]);
    } else if (!std::strcmp(argv[i], "--tls-cert")) {
      cert = argv[i + 1];
    } else if (!std::strcmp(argv[i], "--tls-key")) {
      key = argv[i + 1];
    } else {
      Usage();
    }
  }
  if (api != "cq" && api != "callback") Usage();

  std::shared_ptr<grpc::ServerCredentials> creds = grpc::InsecureServerCredentials();
  if (cert) {
    grpc::SslServerCredentialsOptions options;
    options.pem_key_cert_pairs.push_back({ReadFile(key), ReadFile(cert)});
    creds = grpc::SslServerCredentials(options);
  }

  grpc::ServerBuilder builder;
  builder.AddListeningPort(addr, creds);
  CallbackService callback_service;
  bench::Bench::AsyncService async_service;
  std::vector<std::unique_ptr<grpc::ServerCompletionQueue>> queues;
  if (api == "callback") {
    builder.RegisterService(&callback_service);
  } else {
    builder.RegisterService(&async_service);
    for (int i = 0; i < threads; i++) queues.push_back(builder.AddCompletionQueue());
  }
  std::unique_ptr<grpc::Server> server = builder.BuildAndStart();
  if (!server) {
    std::fprintf(stderr, "server-cpp: cannot listen on %s\n", addr.c_str());
    return 1;
  }
  if (api == "callback") {
    server->Wait();
    return 0;
  }

  std::vector<std::unique_ptr<Call>> calls;
  for (auto& cq : queues) {
    for (int i = 0; i < kCallsPerQueue; i++) {
      calls.push_back(std::make_unique<UnaryCall>(&async_service, cq.get()));
      calls.push_back(std::make_unique<StreamCall>(&async_service, cq.get()));
    }
  }
  std::vector<std::thread> workers;
  for (auto& cq : queues) {
    workers.emplace_back([q = cq.get()] {
      void* tag;
      bool ok;
      while (q->Next(&tag, &ok)) static_cast<Call*>(tag)->Proceed(ok);
    });
  }
  for (auto& w : workers) w.join();
  return 0;
}
