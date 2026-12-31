#include "probe_module.hpp"

#include <logos/sdk/provider.hpp>

#include <unistd.h>

#include <atomic>
#include <chrono>
#include <cstdint>
#include <memory>
#include <thread>

namespace {

using namespace logos::sdk;
using logos::module::ProbeModuleBase;

class ProbeModule final : public ProbeModuleBase {
public:
    explicit ProbeModule(const Services& services) : services_(services) {}

    Result<::probe::Hold_response> hold(Invocation& inv, const ::probe::Hold_request& req) override {
        const auto until = std::chrono::steady_clock::now() + std::chrono::milliseconds(req.ms);
        while (std::chrono::steady_clock::now() < until) {
            if (req.heed && inv.is_cancelled()) return unexpected(Failure(ErrorCode::Cancelled, "the caller gave up"));
            std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }
        ::probe::Hold_response out;
        out.ms = req.ms;
        return out;
    }

    Result<::probe::Bump_response> bump(Invocation&, const ::probe::Bump_request& req) override {
        ::probe::Bump_response out;
        out.total = total_ += req.by;
        out.pid = static_cast<std::uint32_t>(::getpid());
        ::probe::Bumped_event event;
        event.total = out.total;
        if (auto done = publish(services_, event); !done) return unexpected(std::move(done).error());
        return out;
    }

private:
    Services services_;
    std::atomic<std::uint64_t> total_{0};
};

}  // namespace

namespace logos {
namespace module LOGOS_SDK_HIDDEN {

::logos::sdk::Result<std::unique_ptr<ProbeModuleBase>> create_probe_module(const ::logos::sdk::ModuleInit& init) {
    return std::unique_ptr<ProbeModuleBase>(std::make_unique<ProbeModule>(init.services));
}

}  // namespace module
}  // namespace logos
