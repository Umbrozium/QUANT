#if QUANT_EXPERIMENTAL_LIMITER
import Foundation

/// A fixed limiter for the opt-in local build. Authorization applies to this
/// one connection. No credentials, reusable authorization rights or executable
/// paths cross it. An idle helper holds no network rules or PF enable token.
enum TrafficHelper {
    // dnctl multiplies into a signed 32-bit bit rate. Keep a little headroom.
    static let rates = 12_500...250_000_000

    static func command(socket: String, rate: Int, oneApp: Bool, reusable: Bool) -> Process {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        task.arguments = ["-e", authorize, limiter, socket, oneApp ? "app" : "mac",
                          String(rate * 8), String(Int.random(in: 20_000...59_999)),
                          String(UUID().uuidString.prefix(8)).lowercased(), reusable ? "session" : "once"]
        task.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        return task
    }

    private static let authorize = """
    on run argv
        set commandLine to "/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C /bin/zsh -f -c "
        set commandLine to commandLine & quoted form of (item 1 of argv) & " quant-limiter"
        repeat with argument in rest of argv
            set commandLine to commandLine & " " & quoted form of (contents of argument)
        end repeat
        try
            return do shell script commandLine with administrator privileges
        on error number -128
            return "cancelled"
        end try
    end run
    """

    // One random direct child of the system's dummynet hook. Do not edit
    // pf.conf, replace the main ruleset, flush all rules or disable PF.
    static let limiter = #"""
    emulate -R zsh
    unsetopt RCS GLOBAL_RCS
    umask 077
    zmodload zsh/net/socket && zmodload zsh/system || exit 1
    [[ $EUID == 0 && $# == 6 && ( $2 == app || $2 == mac ) ]] || exit 1
    [[ $6 == once || $6 == session ]] || exit 1
    [[ $3 == <100000-2000000000> && $4 == <20000-59999> && $5 =~ '^[0-9a-f]{8}$' ]] || exit 1
    zsocket "$1" || exit 1
    readonly fd=$REPLY number=$4 anchor="com.apple/quant-$5" lifetime=$6
    readonly lock=/private/var/run/org.quant-community.mac.temporary-limit
    mode=$2 bits=$3 idle=0
    held=0 allocated=0 installed=0 token= signature= previous= result=failed

    # Ignore counters and queue depth, which change while traffic is flowing.
    pipeSignature() {
        local listing
        listing=$(/usr/sbin/dnctl pipe list "$number") || return 1
        [[ $listing == "$number:"*" ms "* ]] || return 1
        print -r -- "${listing%% ms *}"
    }
    clearRules() {
        /sbin/pfctl -q -a "$anchor" -f - </dev/null || return 1
        installed=0
    }
    releaseLimit() {
        if (( installed )); then clearRules || clearRules || result=cleanup; fi
        # A rule that could not be removed must never point at a freed pipe.
        if (( allocated && !installed )); then
            if [[ -n $signature && "$(pipeSignature)" == "$signature" ]]; then
                /usr/sbin/dnctl -q pipe delete "$number" || result=cleanup
            else
                result=cleanup
            fi
        fi
        if [[ -n $token ]]; then /sbin/pfctl -q -X "$token" || result=cleanup; fi
        if (( held )); then /bin/rmdir "$lock" || result=cleanup; fi
        held=0 allocated=0 installed=0 token= signature= previous=
    }
    cleanup() {
        trap '' HUP INT TERM PIPE
        releaseLimit
        print -r -- "$result"
    }
    trap cleanup EXIT
    trap 'exit 0' HUP INT TERM PIPE
    fail() { result=$1; exit 0; }

    prepare() {
        local rules pipes entry ref
        /bin/mkdir -m 700 "$lock" || fail conflict
        held=1
        rules=$(/sbin/pfctl -s dummynet) || fail unsupported
        [[ $rules == *'dummynet-anchor "com.apple/*"'* ]] || fail unsupported
        for entry in "${(@f)rules}"; do
            [[ -z $entry || $entry == 'dummynet-anchor "com.apple/*"'* ]] || fail conflict
        done
        rules=$(/sbin/pfctl -a "$anchor" -s dummynet) || fail unsupported
        [[ -z $rules ]] || fail conflict
        pipes=$(/usr/sbin/dnctl pipe list) || fail unsupported
        [[ -z $pipes ]] || fail conflict
        /usr/sbin/dnctl pipe "$number" config bw "${bits}bit/s" || fail failed
        allocated=1
        signature=$(pipeSignature) || fail cleanup
        ref=$(/sbin/pfctl -E 2>&1) || fail failed
        [[ $ref =~ 'Token[[:space:]]*:[[:space:]]*([0-9]+)' ]] || fail cleanup
        token=$match[1]
    }

    while true; do
        # A complete request is at most 3,077 bytes. Fail closed on a partial
        # message rather than turning a truncated port into a different port.
        if (( idle )); then
            # No active filter, no periodic work. EOF still ends the helper.
            sysread -i "$fd" -s 4096 line || fail disconnected
        else
            sysread -i "$fd" -s 4096 -t 5 line || fail disconnected
        fi
        [[ $line == *$'\n' ]] || fail failed
        line=${line%$'\n'}
        [[ $line != STOP ]] || fail stopped
        if (( idle )); then
            [[ $line =~ '^START (app|mac) ([1-9][0-9]{5,9})$' ]] || fail failed
            mode=$match[1] bits=$match[2]
            [[ $bits == <100000-2000000000> ]] || fail failed
            idle=0
            print -r -u "$fd" -- ok || fail disconnected
            continue
        fi
        if [[ $line == PAUSE ]]; then
            [[ $lifetime == session ]] || fail failed
            trap '' HUP INT TERM PIPE
            releaseLimit
            [[ $result != cleanup ]] || fail cleanup
            trap 'exit 0' HUP INT TERM PIPE
            idle=1
            print -r -u "$fd" -- ok || fail disconnected
            continue
        fi
        if [[ $line == "$previous" && -n $previous ]]; then
            print -r -u "$fd" -- ok || fail disconnected
            continue
        fi
        ruleset=()
        if [[ $mode == app ]]; then
            if [[ $line == NONE ]]; then
                if (( installed )); then clearRules || fail cleanup; fi
                previous=$line
                print -r -u "$fd" -- ok || fail disconnected
                continue
            fi
            # Never match a UDP flow just because it shares a TCP port.
            [[ $line == *'|'* ]] || fail failed
            count=0
            for proto in tcp udp; do
                if [[ $proto == tcp ]]; then group=${line%%\|*}; else group=${line#*\|}; fi
                [[ -n $group ]] || continue
                [[ $group =~ '^[1-9][0-9]{0,4}( [1-9][0-9]{0,4})*$' ]] || fail failed
                ports=(${(s: :)group})
                (( count += $#ports, count <= 512 )) || fail failed
                for port in "$ports[@]"; do [[ $port == <1-65535> ]] || fail failed; done
                ruleset+=("dummynet in quick on ! lo0 proto $proto from any to any port { $group } pipe $number")
            done
            (( count > 0 )) || fail failed
        else
            [[ $line == ALL ]] || fail failed
            ruleset=("dummynet in quick on ! lo0 proto { tcp udp } from any to any pipe $number")
        fi
        (( allocated )) || prepare
        /sbin/pfctl -q -a "$anchor" -f - <<< "${(F)ruleset}" || fail failed
        installed=1
        previous=$line
        print -r -u "$fd" -- ok || fail disconnected
    done
    """#
}
#endif
