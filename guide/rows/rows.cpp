// Rows for the generated bridge class against the real Runtime with its real Capability Authority. The C++ SDK's own
// tests use a stand-in for both. One process runs one row, since a process has one bridge:
//
//   rows ROW CONFIG                 prints what it saw, and ends with 0 if that is what the row expects
//   rows facade-… CONFIG FAR PORT   the same, with the provider in another Runtime: FAR is that one's configuration
//   rows serve FAR PORT             that Runtime, which such a row starts and stops itself
//   rows held CONFIG                the program of the row `with-runtime`, which that one starts itself
#include "rows_bridge_host.hpp"  // generated: logos::host::RowsBridge
#include "runtime_host.hpp"      // the guide's

#include <fcntl.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

#include <csignal>

#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <functional>
#include <future>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <utility>
#include <vector>

extern char** environ;

namespace {

using namespace std::chrono_literals;
using logos::host::BindingState;
using logos::host::RowsBridge;
using logos::sdk::ErrorCode;
using tutorial::describe_failure;
using tutorial::say;
using Clock = std::chrono::steady_clock;

// The longest that a function which never waits may take on a busy machine. What it would have to wait for, if it did,
// lasts at least two seconds in every row.
constexpr std::int64_t kAtOnce = 1'000;

bool g_ok = true;
std::function<void()> g_on_red;  // what helps to understand a red row
pid_t g_suspended = -1;          // a provider's process that still stands still when the row ends

template <class... Parts>
bool expect(bool holds, const Parts&... what) {
    if (!holds) g_ok = false;
    say(holds ? "  ok   " : "  RED  ", what...);
    return holds;
}

// The end of every row: without destructors, which a failed shutdown forbids.
[[noreturn]] void leave() {
    if (!g_ok && g_on_red) g_on_red();
    if (g_suspended > 0) ::kill(g_suspended, SIGKILL);
    std::cout.flush();
    std::_Exit(g_ok ? 0 : 1);
}

std::int64_t since(Clock::time_point t) {
    return std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - t).count();
}

bool until(const std::function<bool()>& done, std::chrono::milliseconds limit) {
    const auto end = Clock::now() + limit;
    while (!done()) {
        if (Clock::now() >= end) return false;
        std::this_thread::sleep_for(10ms);
    }
    return true;
}

// What `on_state` said, in its order.
struct States {
    std::mutex mu;
    std::vector<std::pair<std::int64_t, BindingState>> all;  // with the time since the start
    const Clock::time_point begun = Clock::now();

    // After the first `Ready`: before that one the provider may still be starting.
    std::size_t failing() {
        const std::lock_guard<std::mutex> lock(mu);
        std::size_t n = 0;
        for (const auto& [at, s] : all) n += s.count > 0 && s.state == logos::host::State::Failing ? 1 : 0;
        return n;
    }
    // `Ready` is the last word, and there was a failure since the first one.
    bool ready_again() {
        const bool failed = failing() > 0;
        const std::lock_guard<std::mutex> lock(mu);
        return failed && all.back().second.state == logos::host::State::Ready;
    }
    bool missing() {
        const std::lock_guard<std::mutex> lock(mu);
        return !all.empty() && all.back().second.events_may_be_missing;
    }
    void print() {
        const std::lock_guard<std::mutex> lock(mu);
        for (const auto& [at, s] : all) {
            say("       ", at, " ms: state ", static_cast<int>(s.state), ", count ", s.count, s.events_may_be_missing ? ", events may be missing" : "",
                s.failure ? ", " + describe_failure(*s.failure) : "");
        }
    }
    std::uint64_t count() {
        const std::lock_guard<std::mutex> lock(mu);
        return all.empty() ? 0 : all.back().second.count;
    }
};

struct App {
    logos_runtime_t* runtime = nullptr;
    States states;
    std::unique_ptr<RowsBridge> bridge;

    bool start(const char* config_path) {
        logos::host::BridgeCallbacks callbacks;
        callbacks.on_state = [this](std::string_view, const BindingState& s) {
            const std::lock_guard<std::mutex> lock(states.mu);
            states.all.emplace_back(since(states.begun), s);
        };
        auto made = RowsBridge::create(std::move(callbacks));
        if (!made) return expect(false, "create: ", describe_failure(made.error()));
        bridge = std::move(*made);
        const auto bytes = tutorial::read_file_bytes(config_path);
        if (!bytes) return expect(false, "cannot read ", config_path);
        logos_runtime_config_t config{
            .abi_version = LOGOS_RUNTIME_HOST_ABI_VERSION,
            .struct_size = sizeof(config),
            .configuration_format = LCN_RUNTIME_CONFIG_FORMAT_APP_V1,
            .configuration = bytes->data(),
            .configuration_len = bytes->size(),
        };
        return expect(tutorial::check_logos("create", logos_runtime_create(&config, &runtime)) &&
                          tutorial::check_logos("register", logos_runtime_register_binding(runtime, &bridge->binding())) &&
                          tutorial::check_logos("start", logos_runtime_start(runtime)),
                      "the Runtime started");
    }

    logos_error_code_t stop(std::int64_t& ms) {
        const auto begun = Clock::now();
        (void)logos_runtime_request_shutdown(runtime);
        const auto code = logos_runtime_wait_for_shutdown(runtime).code;
        ms = since(begun);
        return code;
    }

    // The end of a row in which nothing is under way any more.
    void end() {
        std::int64_t ms = 0;
        const auto code = stop(ms);
        if (!expect(code == LOGOS_OK, "the shutdown answered ", static_cast<int>(code), " after ", ms, " ms")) return;
        expect(logos_runtime_destroy(runtime).code == LOGOS_OK, "the Runtime was destroyed");
        bridge.reset();
        say("  ok   the bridge was destroyed");
    }
};

probe::Hold_request hold_for(std::uint32_t ms, bool heed) {
    probe::Hold_request r;
    r.ms = ms;
    r.heed = heed;
    return r;
}

probe::Bump_request bump_by(std::uint32_t by) {
    probe::Bump_request r;
    r.by = by;
    return r;
}

// Methods and events, with the rules that were made from the bridge's own file.
void row_ready(App& app) {
    if (auto r = app.bridge->wait_ready(15s); !expect(r.has_value(), "wait_ready", r ? "" : ": " + describe_failure(r.error()))) return;
    std::atomic<std::uint64_t> last{0};
    {
        auto sub = app.bridge->probe().subscribe_bumped_event([&](const probe::Bumped_event& e) { last = e.total; });
        if (!expect(sub.has_value(), "subscribed")) return;
        auto r = app.bridge->probe().bump(bump_by(7));
        expect(r && r->total == 7, "the call was answered");
        expect(until([&] { return last == 7; }, 5s), "the event arrived");
    }
}

// The rules were made from a file that leaves out one method the class asks for. The route is refused as a whole.
void row_short(App& app) {
    const auto begun = Clock::now();
    auto r = app.bridge->wait_ready(15s);
    if (!expect(!r, "wait_ready failed")) return;
    expect(r.error().code == ErrorCode::NotAuthorised, "with NOT_AUTHORISED: ", describe_failure(r.error()));
    expect(r.error().message && r.error().message->starts_with("probe"), "and names the binding");
    expect(since(begun) < 10'000, "before its limit of 15 s, after ", since(begun), " ms");
}

// The provider comes only 5 s later. The wait goes on until then, for one that is configured and does not run yet, and
// for one that is not even created. The second needs the rule for `discover`: without it, a provider that does not
// exist looks like one that is forbidden, and the wait ends at once.
void row_late(App& app, bool create, bool discover) {
    const auto begun = Clock::now();
    std::thread starter([&] {
        std::this_thread::sleep_for(5s);
        logos::runtime_control::Start_module_request start;
        start.module = "probe_module";
        start.instance = "probe";
        if (create) {
            logos::runtime_control::Create_module_request request;
            request.module = "probe_module";
            request.request_key = "rows";
            auto made = app.bridge->runtime_control().create_module(request);
            const auto* named = made ? std::get_if<logos::runtime_control::Create_module_response_AR_Map_instance_module>(&made->arm) : nullptr;
            if (!expect(named != nullptr, "the provider was created after 5 s", made ? "" : ": " + describe_failure(made.error()))) return;
            start.instance = named->instance;
        }
        auto r = app.bridge->runtime_control().start_module(start);
        expect(r.has_value(), "the provider was started after 5 s", r ? "" : ": " + describe_failure(r.error()));
    });
    auto r = app.bridge->wait_ready(30s);
    const auto took = since(begun);
    starter.join();
    const std::string why = r ? "" : ": " + describe_failure(r.error());
    if (discover) {
        expect(r.has_value(), "wait_ready", why);
        expect(took >= 5'000, "it waited, for ", took, " ms");
    } else {
        expect(!r && r.error().code == ErrorCode::NotAuthorised, "wait_ready failed with NOT_AUTHORISED", why);
        expect(took < 5'000, "before the provider was there, after ", took, " ms");
    }
}

// Decisions live 20 s, so the routes are renewed all the time. The window's calls go on, no event is lost, and a call
// that may last longer than the route has left is refused at once with NOT_READY while the lease renews.
void row_renew(App& app) {
    if (auto r = app.bridge->wait_ready(15s); !expect(r.has_value(), "wait_ready")) return;
    std::atomic<std::uint64_t> events{0};
    auto sub = app.bridge->probe().subscribe_bumped_event([&](const probe::Bumped_event&) { ++events; });
    if (!expect(sub.has_value(), "subscribed")) return;

    std::uint64_t submitted = 0;
    std::uint64_t answered = 0;
    std::uint64_t not_ready = 0;
    std::uint64_t other = 0;
    std::int64_t slowest = 0;
    std::thread window([&] {
        const logos::host::WindowThread mark;
        const auto begun = Clock::now();
        while (since(begun) < 50'000) {
            auto done = std::make_shared<std::promise<bool>>();
            auto over = done->get_future();
            const auto asked = Clock::now();
            auto call = app.bridge->calls().probe().bump(
                bump_by(1), [done](auto answer) { done->set_value(answer.has_value()); }, 19'500);
            slowest = std::max(slowest, since(asked));
            if (call) {
                ++submitted;
                if (over.wait_for(20s) == std::future_status::ready && over.get()) ++answered;
            } else if (call.error().code == ErrorCode::NotReady) {
                ++not_ready;
            } else {
                ++other;
            }
            std::this_thread::sleep_for(100ms);
        }
    });
    window.join();
    expect(submitted > 20 && answered == submitted, answered, " of ", submitted, " calls were answered");
    expect(not_ready > 0 && other == 0, not_ready, " were refused with NOT_READY, ", other, " with another code");
    expect(slowest < kAtOnce, "none kept the window for more than ", slowest, " ms");
    expect(until([&] { return events == answered; }, 5s), events, " events arrived");
    expect(app.states.count() == 1 && app.states.failing() == 0, "nothing died, and no renewal failed");
}

// The provider's process stands still. The window's call returns at once and ends by its own limit. When the process
// goes on, the next call works.
void row_suspended(App& app) {
    if (auto r = app.bridge->wait_ready(15s); !expect(r.has_value(), "wait_ready")) return;
    auto who = app.bridge->probe().bump(bump_by(1));
    if (!expect(who && who->pid != static_cast<std::uint32_t>(::getpid()), "the provider has a process of its own")) return;
    const auto pid = static_cast<pid_t>(who->pid);

    std::thread window([&] {
        const logos::host::WindowThread mark;
        ::kill(pid, SIGSTOP);
        std::promise<ErrorCode> ended;
        auto over = ended.get_future();
        const auto asked = Clock::now();
        auto call = app.bridge->calls().probe().bump(
            bump_by(1), [&](auto answer) { ended.set_value(answer ? ErrorCode::Ok : answer.error().code); }, 2'000);
        const auto kept = since(asked);
        if (expect(call.has_value(), "the call was made, in ", kept, " ms")) {
            const bool in_time = over.wait_for(6s) == std::future_status::ready;
            const auto took = since(asked);
            expect(in_time && over.get() == ErrorCode::Timeout, "it ended with TIMEOUT after ", took, " ms");
        }
        expect(kept < kAtOnce, "the window was not kept");
        ::kill(pid, SIGCONT);
        bool works = false;
        for (int i = 0; i < 50 && !works; ++i) {
            std::promise<bool> done;
            auto next = done.get_future();
            auto again = app.bridge->calls().probe().bump(bump_by(1), [&](auto answer) { done.set_value(answer.has_value()); }, 2'000);
            works = again && next.wait_for(3s) == std::future_status::ready && next.get();
            if (!works) std::this_thread::sleep_for(100ms);
        }
        expect(works, "the next call works once the process goes on");
    });
    window.join();
}

// The app quits while a call is under way: a blocking one of another thread, or one of `calls()`. A subscription that
// the client gave is on the same route, and goes after the shutdown, as the SDK's guide says.
struct Quit {
    bool blocking;       // or one of `calls()`
    bool near;           // the provider runs in the app's own process, or else in a Module Host
    bool heed;           // the provider returns when its caller gives up
    bool suspend;        // the provider's process stands still
    logos_error_code_t code;
    std::int64_t from_ms, to_ms;
    bool call_ends;      // the blocking call has ended soon after the answer
};

[[noreturn]] void row_quit(App& app, const Quit& q) {
    auto r = app.bridge->wait_ready(15s);
    auto who = r ? app.bridge->probe().bump(bump_by(1)) : logos::sdk::Result<probe::Bump_response>(logos::sdk::unexpected(r.error()));
    if (!expect(who.has_value(), "ready")) leave();
    expect((who->pid == static_cast<std::uint32_t>(::getpid())) == q.near, "the provider runs in ", q.near ? "this process" : "a process of its own");
    auto sub = std::make_unique<logos::sdk::Result<logos::sdk::Subscription>>(
        app.bridge->probe().subscribe_bumped_event([](const probe::Bumped_event&) {}));
    if (!expect(sub->has_value(), "subscribed")) leave();

    std::atomic<bool> ended{false};
    std::atomic<int> with{-1};
    std::atomic<int> handled{0}, ends{0};  // the call's handler, and the subscription's `on_end`
    std::atomic<std::int64_t> began{-1};   // when the handler did, after the shutdown was asked
    std::atomic<Clock::time_point> asked{Clock::now()};
    std::thread caller;
    std::optional<logos::host::Call> call;
    std::optional<logos::host::Subscription> listener;
    if (q.blocking) {
        caller = std::thread([&] {
            auto answer = app.bridge->probe().hold(hold_for(60'000, q.heed));
            with = answer ? 0 : static_cast<int>(answer.error().code);
            ended = true;
        });
    } else {
        auto heard = app.bridge->events().probe().subscribe_bumped_event([](const probe::Bumped_event&) {}, [&](ErrorCode) { ++ends; });
        if (!expect(heard.has_value(), "subscribed for the window")) leave();
        listener = std::move(*heard);
        auto made = app.bridge->calls().probe().hold(hold_for(60'000, q.heed), [&](auto answer) {
            began = since(asked);
            with = answer ? 0 : static_cast<int>(answer.error().code);
            ++handled;
            ended = true;
        }, 90'000);
        if (!expect(made.has_value(), "the call was made")) leave();
        call = std::move(*made);
    }
    std::this_thread::sleep_for(500ms);
    expect(!ended, "the call is under way");
    if (q.suspend) {
        g_suspended = static_cast<pid_t>(who->pid);
        ::kill(g_suspended, SIGSTOP);
    }

    std::int64_t ms = 0;
    asked = Clock::now();
    const auto code = app.stop(ms);
    expect(code == q.code, "the shutdown answered ", static_cast<int>(code), " after ", ms, " ms");
    expect(ms >= q.from_ms && ms < q.to_ms, "between ", q.from_ms, " and ", q.to_ms, " ms");
    if (q.blocking) {
        const bool over = until([&] { return ended.load(); }, 5s);
        expect(over == q.call_ends, over ? "the call has ended, with " + std::to_string(with) : std::string("the call is still held"));
    } else {
        // The stop gives the call up, and its handler is told so. None begins after `LOGOS_OK`. After another answer one
        // may, so the row only shows when it did.
        std::this_thread::sleep_for(1s);
        expect(handled == 1 && with == static_cast<int>(ErrorCode::Cancelled), "the call's handler began ", handled.load(), " time(s), after ",
               began.load(), " ms, with ", with.load(), "; the shutdown answered after ", ms, " ms");
        if (code == LOGOS_OK) expect(began <= ms, "it began before that answer");
        expect(ends == 0, "the subscription ended without `on_end`");
    }
    if (code != LOGOS_OK) leave();  // the guide's rule: let go of nothing

    const auto letting_go = Clock::now();
    if (caller.joinable()) caller.join();
    sub.reset();
    call.reset();
    listener.reset();
    expect(logos_runtime_destroy(app.runtime).code == LOGOS_OK, "the Runtime was destroyed");
    app.bridge.reset();
    expect(since(letting_go) < 5'000, "letting go took ", since(letting_go), " ms");
    if (!q.blocking) expect(handled == 1 && ends == 0, "neither of them ran since");
    leave();
}

// The app quits while one of `calls()` and a blocking call of another thread are under way on the same binding. The
// provider holds the blocking one longer than the shutdown waits. The stop closes a route only when no operation is
// under way on its handle, so the handler of the other call is told when the blocking one has ended, after the answer.
// The blocking one comes second: before it, `calls()` would wait for it [SPEC INTERFACE l.1946].
[[noreturn]] void row_quit_beside(App& app) {
    if (auto r = app.bridge->wait_ready(15s); !expect(r.has_value(), "wait_ready")) leave();
    std::atomic<std::int64_t> let_go{-1}, began{-1};  // when the blocking call ended, and when the handler began
    std::atomic<int> handled{0}, with{-1};
    std::atomic<Clock::time_point> asked{Clock::now()};
    auto call = app.bridge->calls().probe().hold(hold_for(60'000, false), [&](auto answer) {
        began = since(asked);
        with = answer ? 0 : static_cast<int>(answer.error().code);
        ++handled;
    }, 90'000);
    if (!expect(call.has_value(), "the call was made")) leave();
    std::thread caller([&] {
        (void)app.bridge->probe().hold(hold_for(16'000, false));
        let_go = since(asked);
    });
    std::this_thread::sleep_for(1s);
    expect(let_go < 0 && handled == 0, "both calls are under way");

    std::int64_t ms = 0;
    asked = Clock::now();
    const auto code = app.stop(ms);
    expect(code == LOGOS_ERR_MODULE && let_go < 0, "the shutdown gave up after ", ms, " ms, with ", static_cast<int>(code));
    expect(handled == 0, "no handler has begun by then");
    (void)until([&] { return handled > 0; }, 15s);
    std::this_thread::sleep_for(500ms);
    expect(handled == 1 && with == static_cast<int>(ErrorCode::Cancelled), "the handler began ", handled.load(),
           " time(s), after ", began.load(), " ms, with ", with.load());
    expect(let_go >= 0 && began >= let_go - 50, "not before the blocking call had ended, after ", let_go.load(), " ms");
    leave();  // the guide's rule after such an answer: let go of nothing
}

// A call of the window's, to its end. The second value is how long the window was kept.
std::pair<ErrorCode, std::int64_t> ask(App& app, std::uint64_t timeout_ms = 3'000) {
    auto done = std::make_shared<std::promise<ErrorCode>>();
    auto over = done->get_future();
    std::int64_t kept = 0;
    ErrorCode code = ErrorCode::Ok;
    std::thread window([&] {
        const logos::host::WindowThread mark;
        const auto asked = Clock::now();
        auto call = app.bridge->calls().probe().bump(
            bump_by(1), [done](auto answer) { done->set_value(answer ? ErrorCode::Ok : answer.error().code); }, timeout_ms);
        kept = since(asked);
        if (!call) code = call.error().code;
        else if (over.wait_for(std::chrono::milliseconds(timeout_ms + 5'000)) == std::future_status::ready) code = over.get();
        else expect(false, "a call never ended");
    });
    window.join();
    return {code, kept};
}

// The app gives up a call that its provider holds and does not look at: the end comes at once, although the provider
// goes on [SPEC INTERFACE l.2053]. No handler begins after it: not when the provider answers after all, and not when the
// app stops while the provider holds the next one.
[[noreturn]] void row_given_up(App& app, bool near) {
    auto r = app.bridge->wait_ready(15s);
    auto who = r ? app.bridge->probe().bump(bump_by(1)) : logos::sdk::Result<probe::Bump_response>(logos::sdk::unexpected(r.error()));
    if (!expect(who.has_value(), "ready")) leave();
    expect((who->pid == static_cast<std::uint32_t>(::getpid())) == near, "the provider runs in ", near ? "this process" : "a process of its own");

    static std::atomic<int> handled{0};
    const auto give_up = [&](std::uint32_t held_ms) {
        std::thread window([&] {
            const logos::host::WindowThread mark;
            auto call = app.bridge->calls().probe().hold(hold_for(held_ms, false), [](auto) { ++handled; }, 90'000);
            if (!expect(call.has_value(), "a call was made that the provider holds for ", held_ms, " ms")) return;
            std::this_thread::sleep_for(500ms);
            expect(handled == 0, "it is under way");
            const auto asked = Clock::now();
            call->end();
            const auto kept = since(asked);
            expect(kept < kAtOnce, "its end took ", kept, " ms");
        });
        window.join();
    };
    give_up(4'000);
    std::this_thread::sleep_for(6s);
    expect(handled == 0, "the provider has returned since, and no handler ran");

    give_up(60'000);
    const auto asked = Clock::now();
    const auto [code, kept] = ask(app);
    expect(code == ErrorCode::Ok && kept < kAtOnce, "the next call ended with ", static_cast<int>(code), " after ", since(asked), " ms");
    std::int64_t ms = 0;
    const auto answer = app.stop(ms);
    expect(answer == LOGOS_ERR_MODULE, "the shutdown answered ", static_cast<int>(answer), " after ", ms, " ms, since the provider holds the call");
    expect(ms >= 9'000 && ms < 20'000, "which is the grace of 10 s");
    std::this_thread::sleep_for(1s);
    expect(handled == 0, "and no handler ran");
    leave();
}

// The program of the row `with-runtime`: the guide's own `with_runtime`, with a job in a blocking call that its provider
// never ends. What it writes just before the end is not flushed yet. Writing an error to `std::cerr` would flush it too,
// so the two are untied: only the guide's own line brings it out.
int held_at_the_end(const char* config_path) {
    std::cerr.tie(nullptr);
    auto bridge = RowsBridge::create();
    if (!bridge) return 3;
    RowsBridge& app = **bridge;
    static std::atomic<bool> holding{false};
    return tutorial::with_runtime(
        config_path, app.binding(),
        [&app] {
            auto r = app.wait_ready(15s);
            auto who = r ? app.probe().bump(bump_by(1)) : logos::sdk::Result<probe::Bump_response>(logos::sdk::unexpected(r.error()));
            if (!who || who->pid != static_cast<std::uint32_t>(::getpid())) return 4;
            const auto given = app.on_worker([&app] {
                holding = true;
                (void)app.probe().hold(hold_for(600'000, false));
            });
            if (!given || !until([] { return holding.load(); }, 5s)) return 5;
            std::this_thread::sleep_for(500ms);
            std::cout << "THE BODY IS THROUGH\n";
            return 0;
        },
        [] { std::cout << "IT LET GO\n"; });
}

// A long call in a job costs the window nothing, since the worker has a route of its own. The jobs that still wait when
// the app quits are dropped, and what they hold is destroyed on the worker.
[[noreturn]] void row_worker(App& app) {
    if (auto r = app.bridge->wait_ready(15s); !expect(r.has_value(), "wait_ready")) leave();
    std::atomic<bool> holding{false};
    std::atomic<int> held{-1};
    std::thread::id worker;
    auto given = app.bridge->on_worker([&] {
        worker = std::this_thread::get_id();
        holding = true;
        auto answer = app.bridge->probe().hold(hold_for(4'000, true));
        held = answer ? 0 : static_cast<int>(answer.error().code);
    });
    if (!expect(given && until([&] { return holding.load(); }, 5s), "a job runs")) leave();
    std::this_thread::sleep_for(500ms);
    const auto begun = Clock::now();
    const auto [code, kept] = ask(app);
    expect(code == ErrorCode::Ok && held == -1 && kept < kAtOnce, "the window's call was answered after ", since(begun),
           " ms, while the job's was under way");
    expect(until([&] { return held == 0; }, 10s), "the job's call was answered too");

    struct Held {
        std::atomic<int>& gone;
        const std::thread::id& worker;
        ~Held() { gone += std::this_thread::get_id() == worker ? 1 : 100; }
    };
    std::atomic<int> gone{0};
    std::atomic<int> ran{0};
    holding = false;
    held = -1;
    bool taken = app.bridge->on_worker([&] {
        holding = true;
        auto answer = app.bridge->probe().hold(hold_for(60'000, true));
        held = answer ? 0 : static_cast<int>(answer.error().code);
    }).has_value();
    for (int i = 0; i < 3; ++i) {
        taken = taken && app.bridge->on_worker([&ran, mine = std::make_shared<Held>(gone, worker)] { ++ran; }).has_value();
    }
    if (!expect(taken && until([&] { return holding.load(); }, 5s), "a job waits for its call, and three wait for it")) leave();
    app.end();
    expect(held > 0, "the job's call ended with ", held.load());
    expect(ran == 0 && gone == 3, "the three did not run (", ran.load(), "), and went on the worker (", gone.load(), ")");
    leave();
}

// The Runtime of a provider behind a facade, in a process of its own.
int serve(const char* config_path, std::uint16_t port) {
    static App app;
    if (!app.start(config_path)) return 1;
    if (auto r = app.bridge->wait_ready(15s); !expect(r.has_value(), "far: ready")) return 1;
    auto modules = app.bridge->runtime_control().list_modules({});
    if (!expect(modules.has_value(), "far: list_modules")) return 1;
    for (const auto& m : modules->modules) {
        if (m.module != "probe_module" || !m.provider) continue;
        logos::runtime::Tls_tcp_runtime_address address;
        address.host = "127.0.0.1";
        address.port = port;
        address.profile = "logos.remote.tls-tcp";
        logos::runtime_control::Set_provider_export_request request;
        request.export_.enabled = true;
        request.export_.listener.arm = std::move(address);
        request.export_.provider.provider = m.provider->provider;
        auto done = app.bridge->runtime_control().set_provider_export(request);
        if (!expect(done.has_value(), "far: exported", done ? "" : ": " + describe_failure(done.error()))) return 1;
        say("SERVING ", m.provider->provider);
        for (;;) std::this_thread::sleep_for(1s);  // until it is killed
    }
    expect(false, "far: no provider");
    return 1;
}

// This program again, in a process of its own, with both of its outputs in `log`.
pid_t run_again(std::vector<std::string> words, const std::filesystem::path& log) {
    posix_spawn_file_actions_t files;
    posix_spawn_file_actions_init(&files);
    posix_spawn_file_actions_addopen(&files, 1, log.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600);
    posix_spawn_file_actions_adddup2(&files, 1, 2);
    std::vector<char*> argv;
    for (auto& word : words) argv.push_back(word.data());
    argv.push_back(nullptr);
    pid_t pid = -1;
    const int failed = ::posix_spawn(&pid, words[0].c_str(), &files, nullptr, argv.data(), environ);
    posix_spawn_file_actions_destroy(&files);
    expect(failed == 0, "a process was started", failed == 0 ? "" : ", with error " + std::to_string(failed));
    return failed == 0 ? pid : -1;
}

std::string contents(const std::filesystem::path& file) {
    std::ifstream in(file);
    return {std::istreambuf_iterator<char>(in), {}};
}

// The guide's `with_runtime` ends a process that nobody can end otherwise: with the status 1 once the grace is over, with
// what was written before, and without letting go of anything.
void row_with_runtime(const std::string& program, const std::string& config) {
    const auto log = std::filesystem::path(config).replace_extension("txt");
    const auto begun = Clock::now();
    const pid_t pid = run_again({program, "held", config}, log);
    if (pid < 0) return;
    int status = 0;
    const bool over = until([&] { return ::waitpid(pid, &status, WNOHANG) == pid; }, 60s);
    if (!expect(over, "the program ended after ", since(begun), " ms")) {
        ::kill(pid, SIGKILL);
        ::waitpid(pid, &status, 0);
    }
    const auto wrote = contents(log);
    expect(over && WIFEXITED(status) && WEXITSTATUS(status) == 1, "with the status 1: ",
           WIFEXITED(status) ? WEXITSTATUS(status) : -WTERMSIG(status));
    expect(since(begun) >= 9'000, "and not before the grace of 10 s");
    expect(wrote.find("THE BODY IS THROUGH") != std::string::npos, "what it wrote before is there");
    expect(wrote.find("IT LET GO") == std::string::npos, "it let go of nothing");
    if (!g_ok) say(wrote);
}

class Far {
public:
    Far(std::string program, std::filesystem::path config, std::string port)
        : program_(std::move(program)), config_(std::move(config)), port_(std::move(port)) {}
    ~Far() { kill(); }

    bool start() {
        const auto log = config_.parent_path() / ("far-" + std::to_string(++runs_) + ".txt");
        pid_ = run_again({program_, "serve", config_.string(), port_}, log);
        if (pid_ < 0) return false;
        const bool up = until([&] { return contents(log).find("SERVING ") != std::string::npos; }, 30s);
        if (!up) say(contents(log));
        return expect(up, "the provider's Runtime runs");
    }
    void kill() {
        if (pid_ <= 0) return;
        ::kill(pid_, SIGKILL);
        ::waitpid(pid_, nullptr, 0);
        pid_ = -1;
        say("       the provider's Runtime was killed");
    }
    void send(int signal) { ::kill(pid_, signal); }
    // Its trust from the next start on: the file that `rows_config two` wrote as `trust-WHICH.cbor`.
    bool trust(const std::string& which) {
        std::error_code failed;
        const auto dir = config_.parent_path() / "far";
        std::filesystem::rename(dir / ("trust-" + which + ".cbor"), dir / "trust.cbor", failed);
        return expect(!failed, "the provider's Runtime has the trust `", which, "`");
    }

private:
    std::string program_;
    std::filesystem::path config_;
    std::string port_;
    pid_t pid_ = -1;
    int runs_ = 0;
};

// The provider's Runtime starts only later. Until then the wait fails, and says for what.
void row_facade_late(App& app, Far& far) {
    auto r = app.bridge->wait_ready(3s);
    expect(!r && r.error().code != ErrorCode::NotAuthorised && r.error().message && r.error().message->starts_with("probe"),
           "wait_ready failed and names the binding", r ? "" : ": " + describe_failure(r.error()));
    if (!far.start()) return;
    const auto begun = Clock::now();
    r = app.bridge->wait_ready(60s);
    if (!expect(r.has_value(), "ready ", since(begun), " ms after it", r ? "" : ": " + describe_failure(r.error()))) return;
    row_ready(app);
}

// The provider's Runtime goes, and comes back. In between it may have withdrawn its trust in the app. The class then has
// a new route under the same clients and subscriptions, and says that events may be missing.
void row_facade_back(App& app, Far& far, bool lose_trust) {
    if (!far.start()) return;
    if (auto r = app.bridge->wait_ready(30s); !expect(r.has_value(), "wait_ready", r ? "" : ": " + describe_failure(r.error()))) return;
    std::atomic<std::uint64_t> events{0};
    std::atomic<bool> over{false};
    auto sub = app.bridge->events().probe().subscribe_bumped_event([&](const probe::Bumped_event&) { ++events; },
                                                                   [&](ErrorCode) { over = true; });
    expect(sub.has_value(), "subscribed");
    expect(until([&] { return ask(app).first == ErrorCode::Ok && events > 0; }, 15s), "calls are answered, and events arrive");
    expect(app.states.count() == 1, "the state is Ready, for the first time");

    far.kill();
    if (lose_trust && (!far.trust("none") || !far.start())) return;
    expect(until([&] { return app.states.failing() > 0; }, 30s), "the state is Failing");
    const auto [code, kept] = ask(app);
    expect(code != ErrorCode::Ok, "a call fails, with ", static_cast<int>(code));
    expect(kept < kAtOnce, "and the window was not kept");
    if (lose_trust) {
        std::this_thread::sleep_for(5s);
        expect(!app.states.ready_again() && ask(app).first != ErrorCode::Ok, "it stays so while the trust is gone");
        far.kill();
        if (!far.trust("again")) return;
    }

    if (!far.start()) return;
    const auto begun = Clock::now();
    if (!expect(until([&] { return app.states.ready_again(); }, 60s), "Ready again, ", since(begun), " ms after it")) return;
    expect(app.states.count() == 1 && app.states.missing(), "with the same count, and events may be missing");
    events = 0;
    expect(until([&] { return ask(app).first == ErrorCode::Ok && events > 0; }, 15s),
           "calls are answered, and events arrive for the same subscription");
    expect(!over, "which has not ended");
}

// The provider's Runtime stands still, with its connection open. Nothing says so: the call ends by its own limit.
void row_facade_silent(App& app, Far& far) {
    if (!far.start()) return;
    if (auto r = app.bridge->wait_ready(30s); !expect(r.has_value(), "wait_ready")) return;
    expect(ask(app).first == ErrorCode::Ok, "a call was answered");
    far.send(SIGSTOP);
    const auto begun = Clock::now();
    const auto [code, kept] = ask(app, 2'000);
    expect(code == ErrorCode::Timeout, "the call ended with ", static_cast<int>(code), " after ", since(begun), " ms");
    expect(kept < kAtOnce, "the window was not kept");
    far.send(SIGCONT);
    expect(until([&] { return ask(app).first == ErrorCode::Ok; }, 30s), "calls are answered once it goes on");
}

}  // namespace

int main(int argc, char** argv) {
    std::signal(SIGPIPE, SIG_IGN);
    const std::string row = argc < 2 ? "" : argv[1];
    if (row == "serve" && argc == 4) std::_Exit(serve(argv[2], static_cast<std::uint16_t>(std::stoul(argv[3]))));
    if (argc != (row.starts_with("facade-") ? 5 : 3)) return 2;
    if (row == "held") return held_at_the_end(argv[2]);

    // The grace is the default, 10 s.
    const std::map<std::string, Quit> quits{
        // name                      blocking near   heed   suspend  code              from    to      the call ends
        {"quit-blocking-heed",       {true,   false, true,  false, LOGOS_OK,         0,      8'000,  true}},
        {"quit-blocking-deaf",       {true,   false, false, false, LOGOS_ERR_MODULE, 9'000,  20'000, true}},
        {"quit-blocking-suspended",  {true,   false, true,  true,  LOGOS_ERR_MODULE, 9'000,  20'000, true}},
        {"quit-blocking-near",       {true,   true,  false, false, LOGOS_ERR_MODULE, 9'000,  20'000, false}},
        {"quit-call-heed",           {false,  false, true,  false, LOGOS_OK,         0,      8'000,  true}},
        {"quit-call-deaf",           {false,  false, false, false, LOGOS_ERR_MODULE, 9'000,  20'000, true}},
        {"quit-call-suspended",      {false,  false, true,  true,  LOGOS_ERR_MODULE, 9'000,  20'000, true}},
        {"quit-call-near",           {false,  true,  false, false, LOGOS_ERR_MODULE, 9'000,  20'000, false}},
    };

    say("ROW ", row);
    if (row == "with-runtime") {
        row_with_runtime(argv[0], argv[2]);
        leave();
    }
    static App app;  // never destroyed after a failed shutdown: those rows end with `std::_Exit`
    g_on_red = [] { app.states.print(); };
    if (!app.start(argv[2])) std::_Exit(1);
    if (const auto q = quits.find(row); q != quits.end()) row_quit(app, q->second);
    if (row == "quit-call-beside") row_quit_beside(app);
    if (row.starts_with("given-up-")) row_given_up(app, row == "given-up-near");
    if (row.starts_with("facade-")) {
        Far far(argv[0], argv[3], argv[4]);
        if (row == "facade-late") row_facade_late(app, far);
        else if (row == "facade-lost") row_facade_back(app, far, false);
        else if (row == "facade-trust") row_facade_back(app, far, true);
        else if (row == "facade-silent") row_facade_silent(app, far);
        else expect(false, "there is no such row");
    } else if (row == "ready") row_ready(app);
    else if (row == "short") row_short(app);
    else if (row == "late") row_late(app, false, true);
    else if (row == "created") row_late(app, true, true);
    else if (row == "created-no-discover") row_late(app, true, false);
    else if (row == "renew") row_renew(app);
    else if (row == "worker") row_worker(app);
    else if (row == "suspended") row_suspended(app);
    else expect(false, "there is no such row");
    app.end();
    leave();
}
