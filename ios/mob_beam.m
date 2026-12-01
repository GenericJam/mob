// mob_beam.m — Mob BEAM launcher for iOS.
// Extracted from the per-app beam_main.m stub so app code stays minimal.
// mob_set_startup_phase/error are implemented in mob_nif.m (which imports the
// Swift-generated header) so this file stays free of app-specific includes.

#include "mob_beam.h"
#include "mob_code_versions.h"
#include "mob_dist_cookie.h"
#include "mob_dist_port.h"
#include "mob_erts_dir.h"
#include "mob_init_args.h"
#include "mob_log_cap.h"
#include "mob_node_host.h"
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// EPMD compiled into the binary (epmd.c / epmd_srv.c / epmd_cli.c compiled
// with -Dmain=epmd_ios_main). Only present in device builds; the simulator
// connects to the Mac's EPMD via the shared network stack.
//
// MOB_RELEASE: App Store builds (mix mob.release) drop mob's EPMD and
// development distribution flags. They have no distribution surface unless
// the app explicitly supplies -name/-sname through Mob.InitArgs (normally
// together with its own epmd strategy). Apple may reject arbitrary listeners
// carrying remote-code-execution-shaped traffic, so apps enabling this must
// authenticate and encrypt it deliberately.
#if defined(MOB_BUNDLE_OTP) && !defined(MOB_RELEASE)
extern int epmd_ios_main(int argc, char **argv);
static void *epmd_thread(void *arg) {
    char *args[] = {"epmd", NULL};
    epmd_ios_main(1, args); // runs the EPMD event loop (does not return)
    return NULL;
}
#endif

// Documents/beam_stdout.log takes stdout and stderr: what the BEAM, EPMD and
// NIFs print before (or instead of) Logger. A timer keeps it under
// MOB_LOG_CAP_BYTES (mob_log_cap.h), so a runaway writer can't fill the phone
// (GenericJam/mob#215) and writes cost no more than before.
static char s_beam_log_path[512];
static dispatch_source_t s_beam_log_cap_timer;

static void mob_start_beam_log(const char *docs_dir) {
    snprintf(s_beam_log_path, sizeof(s_beam_log_path), "%s/beam_stdout.log", docs_dir);
    if (mob_log_start(s_beam_log_path, STDOUT_FILENO, STDERR_FILENO) != 0 || s_beam_log_cap_timer)
        return;
    const uint64_t period = (uint64_t)MOB_LOG_CAP_CHECK_SECONDS * NSEC_PER_SEC;
    s_beam_log_cap_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                  dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(s_beam_log_cap_timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)period), period,
                              period / 2);
    dispatch_source_set_event_handler(s_beam_log_cap_timer, ^{
      mob_log_rotate_if_over(s_beam_log_path, MOB_LOG_CAP_BYTES, STDOUT_FILENO, STDERR_FILENO);
    });
    dispatch_resume(s_beam_log_cap_timer);
}

#ifndef MOB_RELEASE
// Resolve the development distribution cookie without shipping a public
// credential: MOB_DIST_COOKIE from the launch env, else the private cookie
// `mix mob.deploy` wrote to <beams_dir>/mob_dist_cookie, else an unlogged
// random one that changes on every launch. See mob_dist_cookie.h.
static const char *resolve_dist_cookie(const char *beams_dir) {
    static char cookie[256];
    switch (mob_resolve_dist_cookie(getenv("MOB_DIST_COOKIE"), beams_dir, cookie, sizeof(cookie))) {
    case MOB_DIST_COOKIE_FROM_ENV:
        NSLog(@"[MobBeam] dist cookie: MOB_DIST_COOKIE");
        break;
    case MOB_DIST_COOKIE_FROM_FILE:
        NSLog(@"[MobBeam] dist cookie: %s/%s", beams_dir, MOB_DIST_COOKIE_FILE);
        break;
    case MOB_DIST_COOKIE_RANDOM:
        NSLog(@"[MobBeam] dist cookie: random for this launch (no usable MOB_DIST_COOKIE, no valid "
              @"%s/%s); mob_dev can't connect — run mix mob.deploy",
              beams_dir, MOB_DIST_COOKIE_FILE);
        break;
    }
    return cookie;
}
#endif

// The app's Erlang init arguments, from $MOB_DATA_DIR/mob_init_args (MOB-406,
// see mob_init_args.h). Static: argv points into its buffer.
static mob_init_args s_init_args;

// Compile-time defaults (simulator). Override via -D flags for device builds.
//
// On simulator the OTP runtime is not bundled in the .app — it's written to a
// directory on the Mac filesystem that the simulator app can read. The legacy
// path was hardcoded to /tmp/otp-ios-sim; mob_new ≥ 0.1.20 instead resolves
// the runtime dir from the MOB_SIM_RUNTIME_DIR env var (passed by mix mob.deploy
// via simctl's SIMCTL_CHILD_* mechanism) and defaults to ~/.mob/runtime/ios-sim.
//
// resolve_sim_otp_root() below handles both paths so old and new projects work
// against the same compiled mob_beam.m.
#ifndef OTP_ROOT_LEGACY
#define OTP_ROOT_LEGACY "/tmp/otp-ios-sim"
#endif
#ifndef OTP_RELEASE
#define OTP_RELEASE "29"
#endif

// Resolve the simulator's OTP runtime root at startup.
//
// Resolution order:
//   1. MOB_SIM_RUNTIME_DIR env var if set (passed via SIMCTL_CHILD_*)
//   2. ~/.mob/runtime/ios-sim if that path contains <app_module>/ — the new
//      canonical location written by `mix mob.cache` and `mix mob.deploy`
//   3. /tmp/otp-ios-sim — legacy fallback for projects whose ios/build.sh
//      predates MOB_SIM_RUNTIME_DIR support (pre-mob_new 0.1.20)
//
// app_module is required for #2 so we don't pick a runtime that has no
// matching <app>.app inside (which is what causes the silent "BEAM exits
// 135ms after Starting BEAM" symptom — see common_fixes.md).
//
// Without #2, launches outside `mix mob.deploy` (Springboard tap, Xcode Run,
// `xcrun simctl launch`, MCP launch_app) inherit no env vars and resolve to
// /tmp/otp-ios-sim regardless of where the runtime actually lives. ERTS then
// fails to start the named app and aborts to stderr — which iOS sim doesn't
// route to os_log, so the failure is invisible.
static const char *resolve_sim_otp_root(const char *app_module) {
    const char *env = getenv("MOB_SIM_RUNTIME_DIR");
    if (env && env[0])
        return env;

    // iOS sim apps inherit HOME pointing to the per-app sandbox container
    // (…/CoreSimulator/Devices/<udid>/data/Containers/Data/Application/<uuid>),
    // not the Mac user's home. The simulator runtime exposes the host's home
    // via SIMULATOR_HOST_HOME — that's the path that contains
    // ~/.mob/runtime/ios-sim. Fall back to HOME so this still works when the
    // binary runs outside simctl (e.g. raw test harness on the Mac).
    const char *home = getenv("SIMULATOR_HOST_HOME");
    if (!home || !home[0])
        home = getenv("HOME");
    if (home && app_module && app_module[0]) {
        static char new_default[1024];
        snprintf(new_default, sizeof(new_default), "%s/.mob/runtime/ios-sim", home);

        char check[1280];
        snprintf(check, sizeof(check), "%s/%s", new_default, app_module);
        struct stat st;
        if (stat(check, &st) == 0 && S_ISDIR(st.st_mode)) {
            return new_default;
        }
    }

    return OTP_ROOT_LEGACY;
}

void mob_init_ui(void) {
    // SwiftUI: the UI is driven by MobViewModel (Swift ObservableObject).
    // No UIViewController reference needed here; the hosting controller is
    // created by MobUIFactory in AppDelegate.m.
    mob_install_notification_delegate();
    mob_install_scene_observers();
    NSLog(@"[MobBeam] mob_init_ui: SwiftUI mode ready");
}

static void mob_write_diag(const char *docs_dir, const char *name, const char *info) {
    char path[1024];
    snprintf(path, sizeof(path), "%s/%s", docs_dir, name);
    FILE *f = fopen(path, "w");
    if (f) {
        fprintf(f, "%s\n", info);
        fclose(f);
    }
}

void mob_start_beam(const char *app_module) {
    mob_set_startup_phase("Setting up BEAM environment…");

    // Resolve Documents dir early for diagnostics.
    NSArray *dp = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *docs_ns = [dp firstObject];
    const char *docs_dir = docs_ns ? [docs_ns UTF8String] : "/tmp";
    mob_write_diag(docs_dir, "mob_diag_a_entered.txt", "mob_start_beam entered");

    // On physical device the OTP runtime is bundled inside the .app — resolve
    // the path at runtime so it works regardless of where iOS installs the app.
    // On simulator the runtime lives on the Mac filesystem; resolve_sim_otp_root()
    // reads MOB_SIM_RUNTIME_DIR (set by mix mob.deploy via simctl) with a /tmp
    // fallback for legacy projects.
#ifdef MOB_BUNDLE_OTP
    NSString *bundle_otp =
        [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"otp"];
    const char *otp_root = [bundle_otp UTF8String];
#else
    const char *otp_root = resolve_sim_otp_root(app_module);
#endif
    const char *otp_release = OTP_RELEASE;
    // The device build passes the tarball's erts dir as -DERTS_VSN. Otherwise
    // (the simulator, whose build doesn't) read it from the runtime: it
    // follows the OTP version mob_dev ships, so it can't be a constant here.
#ifdef ERTS_VSN
    const char *erts_vsn = ERTS_VSN;
#else
    static char erts_vsn_buf[64];
    if (!mob_erts_dir(otp_root, erts_vsn_buf, sizeof(erts_vsn_buf))) {
        NSLog(@"[MobBeam] no erts-* directory under %s", otp_root);
        mob_set_startup_error("OTP runtime missing (no erts-* under the runtime root) — redeploy "
                              "with mix mob.deploy --native");
        return;
    }
    const char *erts_vsn = erts_vsn_buf;
#endif

    mob_write_diag(docs_dir, "mob_diag_b_otp_root.txt", otp_root);

    // Compose dynamic paths that depend on otp_root.
    static char bindir[512], elixir_dir[512], logger_dir[512], boot_path[512];
    snprintf(bindir, sizeof(bindir), "%s/%s/bin", otp_root, erts_vsn);
    snprintf(elixir_dir, sizeof(elixir_dir), "%s/lib/elixir/ebin", otp_root);
    snprintf(logger_dir, sizeof(logger_dir), "%s/lib/logger/ebin", otp_root);
    snprintf(boot_path, sizeof(boot_path), "%s/releases/%s/start_clean", otp_root, otp_release);

    mob_write_diag(docs_dir, "mob_diag_c_paths.txt", bindir);
    NSLog(@"[MobBeam] otp_root=%s erts=%s release=%s", otp_root, erts_vsn, otp_release);

    setenv("BINDIR", bindir, 1);
    setenv("ROOTDIR", otp_root, 1);
    setenv("PROGNAME", "erl", 1);
    setenv("EMU", "beam", 1);
    setenv("HOME", "/tmp", 1);
    // Set MOB_DATA_DIR to the app's Documents directory — persistent storage
    // accessible to the app and backed up by iCloud. Used by the generated Repo
    // module to determine where to place the SQLite database file.
    // Falls back to /tmp when the documents path is unavailable (e.g. on simulator
    // when the sandbox isn't fully resolved at BEAM launch time).
    setenv("MOB_DATA_DIR", docs_dir, 1);

    // Write crash dump to app's Documents so it survives the crash and can be retrieved.
    static char crash_dump[512];
    snprintf(crash_dump, sizeof(crash_dump), "%s/mob_erl_crash.dump", docs_dir);
    setenv("ERL_CRASH_DUMP", crash_dump, 1);
    setenv("ERL_CRASH_DUMP_SECONDS", "30", 1);

    // The app's init arguments, written by Mob.InitArgs.write/1. Honoured in
    // release builds too; that is the point (an app choosing its own
    // -proto_dist needs it in the build it ships).
    {
        char init_args_path[1100];
        if (mob_init_args_load(&s_init_args, docs_dir, init_args_path, sizeof(init_args_path))) {
            NSLog(@"[MobBeam] loaded %d init args from %s", s_init_args.count, init_args_path);
            if (s_init_args.truncated)
                NSLog(@"[MobBeam] %s is over %d bytes or %d args; kept the first %d whole args",
                      init_args_path, MOB_INIT_ARGS_BUF - 1, MOB_INIT_ARGS_MAX, s_init_args.count);
        }
    }

#ifndef MOB_RELEASE
    // An app that names the node itself owns distribution: mob adds none of its
    // development dist flags (two -name flags would be ambiguous), and a busy
    // mob dist port is no reason to stop it booting.
    const int app_owns_dist = !mob_init_args_add_mob_dist(&s_init_args, 0);
    if (app_owns_dist)
        NSLog(@"[MobBeam] app init args set -name/-sname: leaving distribution to the app");
#ifdef MOB_BUNDLE_OTP
    // One mob app per phone runs distribution (MOB-371; see mob_epmd_held).
    // Checked before the dist port, which that other app holds too, so the
    // error names the cause instead of port 9101.
    const int epmd_held = mob_epmd_held(MOB_EPMD_PORT);
    if (epmd_held && !app_owns_dist) {
        const char *msg =
            "Distribution can't start: another mob app on this phone holds EPMD port 4369, "
            "and only one mob app per phone can run with distribution (iOS suspends the "
            "other one, EPMD included). Quit it from the app switcher, then relaunch this "
            "app. mix mob.deploy and mix mob.connect stop the other apps they installed.";
        mob_write_diag(docs_dir, "mob_diag_dist_port.txt", msg);
        mob_set_startup_error(msg); // logs "[MobBeam] ERROR: …" and stalls the screen
        return;
    }
#endif
    // Dist port: see mob_dist_port.h. MOB_DIST_PORT (SIMCTL_CHILD_ or
    // DEVICECTL_CHILD_ prefix when mob_dev launches the app) pins it;
    // otherwise a simulator derives a free one per app and simulator, and a
    // physical device uses 9101. A port that is already taken is reported
    // here: the BEAM would halt on eaddrinuse, writing only to
    // beam_stdout.log, and the app would vanish without a word.
#ifdef MOB_BUNDLE_OTP
    const int dist_simulator = 0;
    const uint32_t dist_addr = INADDR_ANY;
#else
    const int dist_simulator = 1;
    const uint32_t dist_addr = INADDR_LOOPBACK;
#endif
    const char *env_port = getenv("MOB_DIST_PORT");
    mob_dist_port_choice dist = mob_resolve_dist_port(env_port, dist_simulator, app_module,
                                                      getenv("SIMULATOR_UDID"), dist_addr);
    if (env_port && env_port[0] && dist.source != MOB_DIST_PORT_FROM_ENV)
        NSLog(@"[MobBeam] ignoring invalid MOB_DIST_PORT=\"%s\"", env_port);
    if (dist.busy && !app_owns_dist) {
        char msg[640];
        const char *how = dist.source == MOB_DIST_PORT_FROM_ENV
                              ? "Relaunch with another MOB_DIST_PORT (mix mob.deploy "
                                "--dist-port <free port>), or stop the holder."
                              : "Stop the app holding it, or launch with "
                                "MOB_DIST_PORT=<free port>.";
        if (dist.source == MOB_DIST_PORT_FROM_APP_UDID) {
            snprintf(msg, sizeof(msg),
                     "Distribution can't start: no free port in %d-%d (eaddrinuse). "
                     "epmd -names lists the nodes holding them. %s",
                     MOB_DIST_PORT_BASE, MOB_DIST_PORT_BASE + MOB_DIST_PORT_SPAN - 1, how);
        } else {
            snprintf(msg, sizeof(msg),
                     "Distribution can't start: port %d (%s) is already in use "
                     "(eaddrinuse). Find the holder with: lsof -nP -iTCP:%d -sTCP:LISTEN, "
                     "or epmd -names. %s",
                     dist.port, dist.source == MOB_DIST_PORT_FROM_ENV ? "MOB_DIST_PORT" : "default",
                     dist.port, how);
        }
        mob_write_diag(docs_dir, "mob_diag_dist_port.txt", msg);
        mob_set_startup_error(msg); // logs "[MobBeam] ERROR: …" and stalls the screen
        return;
    }
    static char dist_port_min[16], dist_port_max[16];
    snprintf(dist_port_min, sizeof(dist_port_min), "%d", dist.port);
    snprintf(dist_port_max, sizeof(dist_port_max), "%d", dist.port_max);
    if (dist.source == MOB_DIST_PORT_FROM_APP_UDID) {
        NSLog(@"[MobBeam] dist port %d (derived from app and simulator UDID, base %d)", dist.port,
              dist.base);
    } else {
        NSLog(@"[MobBeam] dist port %d (%s)", dist.port,
              dist.source == MOB_DIST_PORT_FROM_ENV ? "MOB_DIST_PORT" : "default");
    }
#endif

    // Determine node hostname:
    //   MOB_BUNDLE_OTP = physical device build (OTP bundled in .app).
    //   Priority: MOB_NODE_HOST (one of the device's own IPv4s) > WiFi/LAN
    //   (10/172/192.168/Tailscale) > USB link-local (169.254.x.x) > 127.0.0.1
    //
    //   WiFi is preferred over USB because the node name is fixed at startup.
    //   If USB were preferred, unplugging the cable would strand the node at a
    //   link-local address that is no longer reachable — requiring an app restart
    //   to regain connectivity. With WiFi first, the node stays reachable on the
    //   same IP whether the cable is plugged in or not.
    //   USB link-local is the fallback for cable-only setups (no WiFi). When the
    //   phone's WiFi is on a network the Mac can't route to, only the cable
    //   reaches it: mob_dev then relaunches with MOB_NODE_HOST set to the
    //   link-local address (MOB-428).
    //   127.0.0.1 is last resort; dist only reachable via iproxy in that case.
    //   The in-process EPMD and dist port both bind 0.0.0.0, so the node is
    //   reachable via any interface regardless of which IP was chosen as the name.
    //   That exposure is why development builds use the private cookie above.
    //
    //   Without MOB_BUNDLE_OTP = simulator build. Simulator shares the Mac's network
    //   stack, including Mac's USB link-local interfaces, so the device's
    //   link-local lookup would return the Mac's USB IP (wrong). Always use
    //   127.0.0.1 on simulator, and listen only there: the Mac's own WiFi
    //   address must not reach it.
#ifdef MOB_BUNDLE_OTP
    // Physical device: MOB_NODE_HOST (one of the device's own addresses,
    // passed by mob_dev when it relaunches over USB) → WiFi/LAN → USB
    // link-local → loopback; see mob_node_host.h. Two physical devices on
    // different LAN IPs already get distinct node names via the @host_ip
    // part. MOB_NODE_SUFFIX is honored here too, for scripted scenarios where
    // multiple builds of the same app run on distinct devices behind one IP
    // (rare, but the override is harmless when unused).
    static char host_ip_buf[INET_ADDRSTRLEN];
    const char *host_ip = "127.0.0.1";
    struct ifaddrs *ifa_list = NULL;
    if (getifaddrs(&ifa_list) == 0) {
        mob_node_host_source src = mob_choose_node_host(getenv("MOB_NODE_HOST"), ifa_list,
                                                        host_ip_buf, sizeof(host_ip_buf));
        freeifaddrs(ifa_list);
        host_ip = host_ip_buf;
        NSLog(@"[MobBeam] node host %s (%s)", host_ip,
              src == MOB_NODE_HOST_FROM_ENV          ? "MOB_NODE_HOST"
              : src == MOB_NODE_HOST_FROM_LAN        ? "WiFi/LAN"
              : src == MOB_NODE_HOST_FROM_LINK_LOCAL ? "USB link-local"
                                                     : "loopback");
    }
    static char eval_expr[280], node_name[128], beams_dir[512];
    snprintf(eval_expr, sizeof(eval_expr), "%s:start().", app_module);
    const char *phys_suffix = getenv("MOB_NODE_SUFFIX");
    if (phys_suffix && phys_suffix[0]) {
        snprintf(node_name, sizeof(node_name), "%s_ios_%s@%s", app_module, phys_suffix, host_ip);
    } else {
        snprintf(node_name, sizeof(node_name), "%s_ios@%s", app_module, host_ip);
    }
#else
    // Simulator: use 127.0.0.1 but include a short suffix so concurrent
    // simulators get unique node names and don't conflict in Mac's EPMD.
    //
    // Node-suffix resolution order (mirrors Android's Mob.Dist behaviour):
    //   1. MOB_NODE_SUFFIX env var — explicit override, e.g. set by
    //      `mix mob.deploy --node-suffix foo` (forwarded to simctl via
    //      SIMCTL_CHILD_MOB_NODE_SUFFIX). Use this when the auto-derived
    //      UDID suffix isn't what you want (running two distinct apps in
    //      one sim, scripting a specific naming scheme, etc.).
    //   2. SIMULATOR_UDID-derived hex (first 8 hex chars). Set
    //      automatically by the iOS simulator runtime; gives every sim a
    //      unique suffix out of the box so concurrent sims don't collide.
    //   3. No suffix — bare `<app>_ios@127.0.0.1`. Only hit when neither
    //      env var is set.
    const char *host_ip = "127.0.0.1";
    const char *node_suffix_override = getenv("MOB_NODE_SUFFIX");
    const char *sim_udid = getenv("SIMULATOR_UDID");
    static char sim_short[64];
    sim_short[0] = '\0';
    if (node_suffix_override && node_suffix_override[0]) {
        strncpy(sim_short, node_suffix_override, sizeof(sim_short) - 1);
        sim_short[sizeof(sim_short) - 1] = '\0';
    } else if (sim_udid) {
        int n = 0;
        for (int i = 0; sim_udid[i] && n < 8; i++) {
            unsigned char c = (unsigned char)sim_udid[i];
            if ((c >= '0' && c <= '9') || (c >= 'A' && c <= 'F') || (c >= 'a' && c <= 'f')) {
                sim_short[n++] = (char)tolower(c);
            }
        }
        sim_short[n] = '\0';
    }
    static char eval_expr[280], node_name[128], beams_dir[512];
    snprintf(eval_expr, sizeof(eval_expr), "%s:start().", app_module);
    if (sim_short[0]) {
        snprintf(node_name, sizeof(node_name), "%s_ios_%s@%s", app_module, sim_short, host_ip);
    } else {
        snprintf(node_name, sizeof(node_name), "%s_ios@%s", app_module, host_ip);
    }
#endif
    mob_write_diag(docs_dir, "mob_diag_host_ip.txt", host_ip);
    snprintf(beams_dir, sizeof(beams_dir), "%s/%s", otp_root, app_module);

#ifdef MOB_BUNDLE_OTP
    // On a physical device the bundle's BEAMs are read-only (code-signed), so
    // `mix mob.deploy` uploads newer ones into Documents/otp with `xcrun
    // devicectl device copy to`. mob_code_versions.h has the layout and the
    // order: the newest complete Documents/otp/<app>.versions/<N>, else the
    // legacy Documents/otp/<app>, else the bundle (MOB-408).
#ifndef MOB_RELEASE
    // Tells mob_dev this runtime reads <app>.versions/.
    if (!mob_code_advertise(docs_dir, app_module))
        NSLog(@"[MobBeam] could not create Documents/otp/%s%s: mob.deploy will use the legacy "
              @"Documents/otp/%s",
              app_module, MOB_CODE_VERSIONS_SUFFIX, app_module);
#endif
    static char bundle_beams[512];
    strlcpy(bundle_beams, beams_dir, sizeof(bundle_beams));
    unsigned long long code_version = 0;
    mob_code_source code_source = mob_code_choose(docs_dir, app_module, bundle_beams, beams_dir,
                                                  sizeof(beams_dir), &code_version);
    // mob_dev waits for this to name the directory it deployed: write it as
    // soon as the choice is made, before the clean-up below.
    mob_write_diag(docs_dir, "mob_diag_beams_dir.txt", beams_dir);
    if (code_source == MOB_CODE_FROM_VERSION) {
        int removed = mob_code_collect_garbage(docs_dir, app_module, code_version);
        NSLog(@"[MobBeam] beams dir: deployed version %llu (%d older removed)", code_version,
              removed);
    } else {
        NSLog(@"[MobBeam] beams dir: %s",
              code_source == MOB_CODE_FROM_LEGACY ? "legacy Documents override" : "app bundle");
    }
#endif

    // MOB_BEAMS_DIR — the directory where app BEAMs (and priv/) are deployed.
    //
    // Ecto.Migrator uses :code.priv_dir(app) to locate migration .exs files, but
    // that requires an OTP lib structure ($OTP_ROOT/lib/APP-VERSION/ebin/). Mob
    // apps use a flat -pa directory, so :code.priv_dir/1 returns {error, bad_name}
    // and Ecto silently reports "Migrations already up" without running anything.
    //
    // Fix: deployer.ex copies priv/ into beams_dir/priv/. App code reads this
    // env var and passes the explicit path to Ecto.Migrator.run/4. See also the
    // corresponding comment in mob_beam.c for the Android side.
    setenv("MOB_BEAMS_DIR", beams_dir, 1);

    // Compile-time default BEAM tuning flags.
    // Overridden at runtime if beams_dir/mob_beam_flags exists
    // (written by `mix mob.deploy --schedulers N` or `--beam-flags "..."`).
    //
    // `-MIscs 128` sets the literal super-carrier to 128 MB. On iOS the runtime
    // can't reserve the OTP default 1 GB literal area (ERTS_LITERAL_VIRTUAL_AREA_SIZE)
    // and falls back to ~10 MB. A large app — e.g. an embedded Livebook — plus a
    // notebook's Mix.install fills that and the VM aborts with
    // "literal_alloc: Cannot allocate N bytes (of type \"literal\")". 128 MB is a
    // virtual (MAP_NORESERVE) reservation, so it costs ~nothing until used and iOS
    // accepts it where 1 GB fails. iOS-only: Android keeps the normal large
    // carrier (don't shrink it here).
    static const char *s_default_flags[] = {"-S", "1:1",   "-SDcpu", "1:1",    "-SDio", "1", "-A",
                                            "1",  "-sbwt", "none",   "-MIscs", "128",   NULL};

    // Runtime override: read whitespace-separated flags from beams_dir/mob_beam_flags.
    static char s_flags_buf[512] = {0};
    static const char *s_runtime_flags[64] = {NULL};
    static int s_runtime_flag_count = 0;
    {
        char flags_path[640];
        snprintf(flags_path, sizeof(flags_path), "%s/mob_beam_flags", beams_dir);
        FILE *f = fopen(flags_path, "r");
        if (f) {
            size_t n = fread(s_flags_buf, 1, sizeof(s_flags_buf) - 1, f);
            fclose(f);
            s_flags_buf[n] = '\0';
            s_runtime_flag_count = 0;
            char *p = s_flags_buf;
            while (*p && s_runtime_flag_count < 63) {
                while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')
                    p++;
                if (!*p)
                    break;
                s_runtime_flags[s_runtime_flag_count++] = p;
                while (*p && *p != ' ' && *p != '\t' && *p != '\n' && *p != '\r')
                    p++;
                if (*p)
                    *p++ = '\0';
            }
            s_runtime_flags[s_runtime_flag_count] = NULL;
            NSLog(@"[MobBeam] loaded %d runtime flags from %s", s_runtime_flag_count, flags_path);
        }
    }

    const char **selected_flags = (s_runtime_flag_count > 0) ? s_runtime_flags : s_default_flags;

    // beam, the emulator flags (at most 63: mob_beam_flags, else the 12
    // defaults), 8 for "-- -root R -bindir B -progname erl --", 14 for mob's
    // dist flags, 12 for "-noshell … -eval E", the app's init args, the NULL.
    _Static_assert(sizeof(s_runtime_flags) / sizeof(s_runtime_flags[0]) == 64,
                   "args[] sizing assumes at most 63 runtime flags");
    static const char *args[1 + 63 + 8 + 14 + 12 + MOB_INIT_ARGS_MAX + 1];
    int ac = 0;
    args[ac++] = "beam";
    for (int i = 0; selected_flags[i]; i++)
        args[ac++] = selected_flags[i];
    // NOTE: the literal super-carrier size is set via -MIscs in selected_flags
    // above (128 MB default; see s_default_flags). iOS rejects the OTP default
    // 1 GB reservation but accepts 128 MB. (A hardcoded "-MIscs 10" used to be
    // appended HERE and silently overrode the 128 above — allocator flags are
    // last-wins — capping the literal area at 10 MB, which crashed Mix.install of
    // any sizable dep once an embedded Livebook had filled it.)
    args[ac++] = "--";
    args[ac++] = "-root";
    args[ac++] = otp_root;
    args[ac++] = "-bindir";
    args[ac++] = bindir;
    args[ac++] = "-progname";
    args[ac++] = "erl";
    args[ac++] = "--";
#ifndef MOB_RELEASE
    // Distribution flags. Omitted for App Store builds — see MOB_RELEASE
    // notes at the top of this file — and when the app's init args name the
    // node (see app_owns_dist above).
    if (mob_init_args_add_mob_dist(&s_init_args, 0)) {
        const char *dist_cookie = resolve_dist_cookie(beams_dir);
        args[ac++] = "-name";
        args[ac++] = node_name;
        args[ac++] = "-setcookie";
        args[ac++] = dist_cookie;
        args[ac++] = "-kernel";
        args[ac++] = "inet_dist_listen_min";
        args[ac++] = dist_port_min;
        args[ac++] = "-kernel";
        args[ac++] = "inet_dist_listen_max";
        args[ac++] = dist_port_max;
#ifndef MOB_BUNDLE_OTP
        args[ac++] = "-kernel";
        args[ac++] = "inet_dist_use_interface";
        args[ac++] = "{127,0,0,1}";
#endif
    }
#else
    // Mark MOB_RELEASE in env so Mob.Dist.ensure_started/1 short-circuits
    // before trying Node.start (which would fail without -name anyway, but
    // the env var lets app code probe for release mode without parsing
    // erl args).
    setenv("MOB_RELEASE", "1", 1);
    (void)node_name;
#endif
    args[ac++] = "-noshell";
    args[ac++] = "-noinput";
    args[ac++] = "-boot";
    args[ac++] = boot_path;
    args[ac++] = "-pa";
    args[ac++] = elixir_dir;
    args[ac++] = "-pa";
    args[ac++] = logger_dir;
    args[ac++] = "-pa";
    args[ac++] = beams_dir;
    args[ac++] = "-eval";
    args[ac++] = eval_expr;
    // After mob's own, so they can't displace them. The shared helper is also
    // exercised in release mode by test/native/init_args_test.c.
    ac = mob_init_args_append(&s_init_args, args, ac, (int)(sizeof(args) / sizeof(args[0])));
    if (ac < 0) {
        mob_set_startup_error("Too many BEAM init arguments");
        NSLog(@"[MobBeam] internal argv capacity is too small");
        return;
    }
    NSLog(@"[MobBeam] mob_start_beam: starting BEAM module=%s argc=%d", app_module, ac);
    mob_set_startup_phase("Starting BEAM…");
    mob_write_diag(docs_dir, "mob_diag_d_erl_start.txt", "calling erl_start");

    // Redirect stdout/stderr to a log file so BEAM error output is captured.
    mob_start_beam_log(docs_dir);

#if defined(MOB_BUNDLE_OTP) && !defined(MOB_RELEASE)
    // Start EPMD as a thread so the BEAM can register for distribution.
    // On simulator the Mac's EPMD is reachable via the shared network stack;
    // on device there is no host EPMD, so we run our own in-process.
    // App Store builds (MOB_RELEASE) drop EPMD entirely.
    //
    // Only reached with 4369 held when the app owns distribution (the check
    // above stops every other launch): a second EPMD would exit(0) and take
    // the app with it, so it is not started.
    if (epmd_held) {
        NSLog(@"[MobBeam] EPMD port %d held by another app: not starting EPMD", MOB_EPMD_PORT);
    } else {
        pthread_t epmd_t;
        pthread_create(&epmd_t, NULL, epmd_thread, NULL);
        pthread_detach(epmd_t);
        usleep(300000); // 300ms — give EPMD time to bind port 4369
    }
#endif

    void erl_start(int, char **);
    erl_start(ac, (char **)args);
    mob_runtime_down();
    mob_write_diag(docs_dir, "mob_diag_e_erl_exited.txt", "erl_start returned");
    mob_set_startup_error("BEAM exited unexpectedly — check Documents/mob_erl_crash.dump");
    NSLog(@"[MobBeam] mob_start_beam: erl_start returned (unexpected)");
}
