// The configurations of the rows, written with the guide's own generator: this file is that one with another `main`.
//
//   rows_config near OUT STATE LIB HOST_PROGRAM BRIDGE near|far VALIDITY_MS [late|created] [no-discover]
//     one Runtime with the provider in it, in the app's process (`near`) or in a Module Host (`far`). The orchestrator
//     starts the provider. With `late` the app does, and with `created` the app also creates it
//   rows_config two DIR LIB HOST_PROGRAM BRIDGE PORT
//     two Runtimes: DIR/far.cbor for the provider's, and what `join` needs for the app's. BRIDGE is the far one's
//   rows_config join DIR BRIDGE
//     DIR/app.cbor, and in DIR/far.cbor the rules that `lcn-app-config bridge` asks of that Runtime's operator
#define main guide_main
#include "gen_config.cpp"
#undef main

#include "probe_module.hpp"

#include <algorithm>
#include <tuple>

namespace {

// `rules` without each scope that `drop` names.
template <class Drop>
void drop_scopes(std::vector<Value>& rules, Drop drop) {
    for (Value& rule : rules) {
        Value* scopes = rule.find_mut("scopes");
        if (scopes != nullptr) std::erase_if(scopes->items(), drop);
    }
}

bool only_discover(const Value& scope) {
    const Value* actions = scope.find("actions");
    return actions != nullptr && actions->items().size() == 1 && actions->items()[0].text_view() == "discover";
}

// The Runtime names an instance that is created while it runs, so the rules name the provider by its module.
void name_by_module(Value& v) {
    if (Value* names = v.find_mut("instances"); names != nullptr && names->items().size() == 1 &&
                                                names->items()[0].text_view() == "probe") {
        v = cbor_map({{"modules", cbor_text_set({"probe_module"})}});
        return;
    }
    for (Value& item : v.items()) name_by_module(item);
    for (auto& entry : v.entries()) name_by_module(entry.value);
}

Value may_start() {
    return allow_rule(cbor_map({{"instances", cbor_text_set({"bridge"})}}),
                      {cbor_map({{"kind", Value::text("module-execution")},
                                 {"targets", cbor_map({{"modules", cbor_text_set({"probe_module"})}})},
                                 {"actions", cbor_text_set({"start"})}})});
}

// The provider's entry in `declarations`, from the one in `modules`.
Value declared(Value module) {
    std::erase_if(module.entries(), [](const auto& e) {
        return e.key.text_view() == "instance" || e.key.text_view() == "state_assignment";
    });
    return module;
}

Value runtime_at(const fs::path& base, const fs::path& host_program) {
    return cbor_map({{"work_dir", Value::text((base / "work").string())},
                     {"state_root", Value::text((base / "state").string())},
                     {"store_dir", Value::text((base / "store").string())},
                     {"module_host", Value::text(fs::canonical(host_program).string())}});
}

const auto& probe_root() { return ::logos::sdk::gen::doc_probe::document.root; }

Value read_value(const fs::path& file) {
    auto v = ::logos::sdk::cbor::decode(read_file_bytes(file));
    if (!v) die("not a CBOR value: " + file.string());
    return std::move(*v);
}

const Value& field(const Value& v, std::string_view key) {
    const Value* x = v.find(key);
    if (x == nullptr) die("there is no " + std::string(key));
    return *x;
}

int near_config(int argc, char** argv) {
    if (argc < 9) die("near OUT STATE LIB HOST_PROGRAM BRIDGE near|far VALIDITY_MS [late|created] [no-discover]");
    bool late = false;
    bool created = false;
    bool no_discover = false;
    for (int i = 9; i < argc; ++i) {
        const std::string_view arg = argv[i];
        if (arg == "late") late = true;
        else if (arg == "created") late = created = true;
        else if (arg == "no-discover") no_discover = true;
        else die("unknown word: " + std::string(arg));
    }
    fs::create_directories(argv[3]);

    BridgeEntries bridge = read_bridge_entries(argv[6]);
    if (no_discover) drop_scopes(bridge.rules, only_discover);

    std::vector<Value> rules = late ? base_ca_and_orch_rules({}, bridge.orchestrator_scope)
                                    : base_ca_and_orch_rules({"probe"}, bridge.orchestrator_scope);
    rules.insert(rules.end(), bridge.rules.begin(), bridge.rules.end());
    if (late) rules.push_back(may_start());
    if (created) {
        for (Value& rule : rules) name_by_module(rule);
    }
    Value policy = authority_policy("rows", std::move(rules));
    *policy.find_mut("policy")->find_mut("decision_validity_ms") = Value::uint(std::stoull(argv[8]));

    Value cfg = cbor_map({
        {"core_version", Value::text(bridge.core_version)},
        {"runtime", runtime_at(fs::canonical(argv[3]), argv[5])},
        {"policy", std::move(policy)},
        {"orchestration", Value::text("orch")},
        {"builtin_orchestrator", Value::boolean(true)},
        {"modules", Value::array({
             late ? orch_module({{bridge.default_module, bridge.default_instance}})
                  : orch_module({{"probe_module", "probe"}, {bridge.default_module, bridge.default_instance}}),
             static_module("ca", "logos_capability_authority", "logos_capability_authority"),
             bridge.module,
         })},
    });
    Value probe = dynamic_module("probe", "probe_module", argv[4], probe_root(), std::string_view(argv[7]) == "far");
    if (created) {
        cfg.entries().push_back({Value::text("declarations"), Value::array({declared(std::move(probe))})});
    } else {
        cfg.find_mut("modules")->items().push_back(std::move(probe));
    }
    write_file_mode(argv[2], ::logos::sdk::cbor::encode(cfg), 0644);
    return 0;
}

// Like `snapshot_for_peer`, for a later revision of the trust, and with the peer's enrollment withdrawn if it is not
// `active`. A Runtime takes no snapshot that leaves out one it has enrolled.
std::vector<std::uint8_t> trust_in(const Identity& peer, std::uint64_t revision, bool active = true) {
    auto snapshot = ::logos::sdk::cbor::decode(snapshot_for_peer(peer));
    *snapshot->find_mut("revision") = Value::uint(revision);
    Value& record = snapshot->find_mut("records")->items()[0];
    *record.find_mut("revision") = Value::uint(revision);
    if (!active) {
        *record.find_mut("status") = Value::text("revoked");
        *record.find_mut("keys") = Value::array({});
        std::erase_if(record.entries(), [](const auto& e) { return e.key.text_view() == "anchor"; });
        *snapshot->find_mut("anchors") = Value::array({});
    }
    return ::logos::sdk::cbor::encode(*snapshot);
}

Value remote_side(const fs::path& dir) {
    return cbor_map({{"snapshot_file", Value::text((dir / "trust.cbor").string())},
                     {"in_process", cbor_map({{"key_file", Value::text((dir / "key.p8").string())},
                                              {"certificate_file", Value::text((dir / "cert.der").string())}})}});
}

int two_configs(int argc, char** argv) {
    if (argc != 7) die("two DIR LIB HOST_PROGRAM BRIDGE PORT");
    fs::create_directories(argv[2]);
    const fs::path dir = fs::canonical(argv[2]);
    const Identity app = make_identity();
    const Identity far = make_identity();
    for (const auto& [name, own, peer] : {std::tuple{"app", &app, &far}, std::tuple{"far", &far, &app}}) {
        write_file_mode(dir / name / "key.p8", own->pkcs8, 0600);
        write_file_mode(dir / name / "cert.der", own->cert, 0644);
        write_file_mode(dir / name / "trust.cbor", trust_in(*peer, 1), 0600);
        write_file_mode(dir / (std::string(name) + ".id"),
                        std::span(reinterpret_cast<const std::uint8_t*>(own->id.data()), own->id.size()), 0644);
    }
    // The provider's Runtime withdraws its trust in the app, and gives it back.
    write_file_mode(dir / "far" / "trust-none.cbor", trust_in(app, 2, false), 0600);
    write_file_mode(dir / "far" / "trust-again.cbor", trust_in(app, 3), 0600);

    BridgeEntries bridge = read_bridge_entries(argv[5]);
    auto rules = base_ca_and_orch_rules({"probe"}, bridge.orchestrator_scope);
    rules.insert(rules.end(), bridge.rules.begin(), bridge.rules.end());
    Value runtime = runtime_at(dir / "far", argv[4]);
    runtime.entries().push_back({Value::text("runtime_instance_id"), Value::text(far.id)});
    Value remote = remote_side(dir / "far");
    remote.entries().push_back(
        {Value::text("listeners"),
         Value::array({cbor_map({{"address", cbor_map({{"transport", Value::text("tls-tcp")},
                                                       {"profile", Value::text("logos.remote.tls-tcp")},
                                                       {"host", Value::text("127.0.0.1")},
                                                       {"port", Value::uint(std::stoull(argv[6]))}})},
                                 {"enabled", Value::boolean(true)},
                                 {"runtime_control_enabled", Value::boolean(true)}})})});
    Value cfg = cbor_map({
        {"core_version", Value::text(bridge.core_version)},
        {"runtime", std::move(runtime)},
        {"policy", authority_policy("rows.far", std::move(rules))},
        {"orchestration", Value::text("orch")},
        {"builtin_orchestrator", Value::boolean(true)},
        {"modules", Value::array({
             orch_module({{"probe_module", "probe"}, {bridge.default_module, bridge.default_instance}}),
             static_module("ca", "logos_capability_authority", "logos_capability_authority"),
             bridge.module,
             dynamic_module("probe", "probe_module", argv[3], probe_root(), true),
         })},
        {"remote", std::move(remote)},
    });
    write_file_mode(dir / "far.cbor", ::logos::sdk::cbor::encode(cfg), 0644);
    return 0;
}

int join_configs(int argc, char** argv) {
    if (argc != 4) die("join DIR BRIDGE");
    const fs::path dir = fs::canonical(argv[2]);
    BridgeEntries bridge = read_bridge_entries(argv[3]);
    const Value doc = read_value(argv[3]);

    Value far = read_value(dir / "far.cbor");
    Value& far_rules = *far.find_mut("policy")->find_mut("policy")->find_mut("rules");
    std::vector<Value> both = far_rules.items();
    for (const Value& operator_of : field(doc, "operators").items()) {
        for (const char* part : {"rules", "optional"}) {
            const auto& asked = field(operator_of, part).items();
            both.insert(both.end(), asked.begin(), asked.end());
        }
    }
    far_rules = cbor_set(std::move(both));  // each rule once, also one that this Runtime's own bridge asks for
    write_file_mode(dir / "far.cbor", ::logos::sdk::cbor::encode(far), 0644);

    std::vector<Value> facades;
    for (const Value& facade : field(doc, "facades").items()) {
        facades.push_back(cbor_map({{"provider", Value::text("remote-probe")},
                                    {"module", field(facade, "module")},
                                    {"primary_contract", schema_commitment(probe_root())},
                                    {"target", field(facade, "target")},
                                    {"started", Value::boolean(true)}}));
    }
    auto rules = base_ca_and_orch_rules({}, bridge.orchestrator_scope);
    rules.insert(rules.end(), bridge.rules.begin(), bridge.rules.end());
    const auto id = read_file_bytes(dir / "app.id");
    Value runtime = runtime_at(dir / "app", field(field(far, "runtime"), "module_host").text_view());
    runtime.entries().push_back({Value::text("runtime_instance_id"), Value::text(std::string(id.begin(), id.end()))});
    Value remote = remote_side(dir / "app");
    remote.entries().push_back({Value::text("facades"), Value::array(std::move(facades))});
    Value cfg = cbor_map({
        {"core_version", Value::text(bridge.core_version)},
        {"runtime", std::move(runtime)},
        {"policy", authority_policy("rows.app", std::move(rules))},
        {"orchestration", Value::text("orch")},
        {"builtin_orchestrator", Value::boolean(true)},
        {"modules", Value::array({
             orch_module({{bridge.default_module, bridge.default_instance}}),
             static_module("ca", "logos_capability_authority", "logos_capability_authority"),
             bridge.module,
         })},
        {"remote", std::move(remote)},
    });
    write_file_mode(dir / "app.cbor", ::logos::sdk::cbor::encode(cfg), 0644);
    return 0;
}

}  // namespace

int main(int argc, char** argv) {
    const std::string_view what = argc < 2 ? "" : argv[1];
    if (what == "near") return near_config(argc, argv);
    if (what == "two") return two_configs(argc, argv);
    if (what == "join") return join_configs(argc, argv);
    die("usage: rows_config near|two|join ...");
}
