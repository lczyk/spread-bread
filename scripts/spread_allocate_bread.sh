set -e

ver=$(echo "$SPREAD_SYSTEM" | cut -d- -f2)   # e.g., ubuntu-24.04-amd64 -> 24.04
arch=$(echo "$SPREAD_SYSTEM" | cut -d- -f3)  # e.g., ubuntu-24.04-amd64 -> amd64
echo "ver: $ver"
echo "arch: $arch"
case "$arch" in
    armhf) platform=linux/arm/v7 ;;  # docker's name for it
    *)     platform="linux/$arch" ;;
esac

image="ghcr.io/lczyk/spread-bread/bread:$ver"
echo "image: $image"

# Networking mode: how spread reaches the container's sshd.
#   bridge  -- connect to the container's docker bridge IP. Works where the host
#              shares the docker bridge network (linux native), so 172.17.x.x is
#              routable from the spread host.
#   publish -- publish sshd to 127.0.0.1:<ephemeral host port> and connect there.
#              Needed where the bridge IP is not host-routable, e.g. Docker
#              Desktop on macOS (docker runs in a VM).
# Default is per-OS; override with BREAD_NET=bridge|publish.
mode="${BREAD_NET:-}"
if [ -z "$mode" ]; then
    case "$(uname -s)" in
        Darwin) mode=publish ;;
        *)      mode=bridge ;;
    esac
fi
case "$mode" in
    bridge|publish) ;;
    *) echo "BREAD_NET must be 'bridge' or 'publish', got: '$mode'" >&2; exit 1 ;;
esac
echo "net mode: $mode"

if [ "$mode" = bridge ]; then
    # Use a counter file to ensure unique container names.
    # snippet thanks to @lengau
    # https://github.com/canonical/charmcraft/blob/120a00a50f7ed3d0ae2fc2bea69e2e43b68b1594/spread.yaml#L72-L79
    sleep 0.$RANDOM  # Minimize chances of a race condition
    # Kept out of the project tree: whatever lives there is packed up and
    # shipped to every container.
    export counter_file="${TMPDIR:-/tmp}/spread-bread-worker-num"
    instance_num=$(
        flock -x $counter_file bash -c '
        [ -s $counter_file ] || echo 0 > $counter_file
        num=$(< $counter_file) && echo $num
        echo $(( $num + 1 )) > $counter_file'
    )
    container_name="bread-${ver}-${arch}-${instance_num}"
    publish_flag=""
else
    # publish mode: no shared counter file (no flock dependency); a pid+RANDOM
    # suffix is unique enough for a name. Docker picks the free host port.
    container_name="bread-${ver}-${arch}-$$-${RANDOM}"
    publish_flag="-p 127.0.0.1::22"
fi
echo "container_name: $container_name"

docker run \
    --rm \
    --platform "$platform" \
    -e DEBIAN_FRONTEND=noninteractive \
    -e "usr=$SPREAD_SYSTEM_USERNAME" \
    -e "pass=$SPREAD_SYSTEM_PASSWORD" \
    $publish_flag \
    --label spread-bread \
    --name "$container_name" \
    -d "$image"

# --rm only fires once the container stops, so a failed allocation has to remove
# it. Keep this silent: spread reads FATAL off the last line of output.
trap 'docker rm -f "$container_name" >/dev/null 2>&1 || true' EXIT

# sshd is up within a second or two. The bound and the liveness check are
# backstops: a container that dies on start would otherwise spin here until
# spread's own timeout, which reports nothing about the container.
sshd_up=""
for ((i = 0; i < 60; i++)); do
    if docker exec "$container_name" pgrep -x sshd >/dev/null 2>&1; then
        sshd_up=1
        break
    fi
    if ! docker inspect "$container_name" --format '{{.State.Status}}' 2>/dev/null | grep -qx running; then
        echo "$container_name is not running; reproduce with: docker run --rm --platform $platform $image" >&2
        docker logs "$container_name" >&2 2>&1 || true
        exit 1
    fi
    sleep 1
done
if [ -z "$sshd_up" ]; then
    echo "sshd did not come up in $container_name after 60s" >&2
    docker logs "$container_name" >&2 2>&1 || true
    exit 1
fi

# A container whose gnu tar cannot extract falls back to bsdtar (see
# images/files/tar-shim.sh); say so rather than swapping the tool silently.
tar_backend=$(docker exec "$container_name" /usr/local/bin/bread-tar-shim --bread-probe 2>/dev/null || echo unknown)
if [ "$tar_backend" = bsdtar ]; then
    note="note: gnu tar cannot extract in $container_name (host emulation); using bsdtar"
    # spread buffers allocate output and only prints it on failure, so the
    # terminal (when there is one) is the only channel a user actually reads.
    echo "$note"
    { [ -w /dev/tty ] && echo "$note" > /dev/tty; } 2>/dev/null || true
fi

# x86_64 jemalloc segfaults under qemu-user on an arm64 host, which hands the
# guest addresses above 2^47. A guest base of 2^47 keeps them below it. sshd
# hands the variable to every session; where no qemu runs, nothing reads it.
# Override, or disable with an empty value, via BREAD_QEMU_GUEST_BASE.
guest_base="${BREAD_QEMU_GUEST_BASE-0x800000000000}"
if [ "$arch" = amd64 ] && [ -n "$guest_base" ]; then
    case "$(docker info --format '{{.Architecture}}' 2>/dev/null)" in
        aarch64|arm64)
            docker exec "$container_name" sh -c \
                "echo 'SetEnv QEMU_GUEST_BASE=$guest_base' >> /etc/ssh/sshd_config && pkill -HUP -ox sshd"
            echo "note: amd64 on an arm64 host; QEMU_GUEST_BASE=$guest_base set in $container_name"
            ;;
    esac
fi

if [ "$mode" = publish ]; then
    host=127.0.0.1
    # The ephemeral host port docker mapped to the container's sshd.
    port=$(docker port "$container_name" 22 | head -n1 | cut -d: -f2)
    [ -n "$port" ] || { echo "could not find published sshd port for $container_name" >&2; exit 1; }
    address="$host:$port"
else
    host=$(docker inspect "$container_name" --format '{{.NetworkSettings.Networks.bridge.IPAddress}}')
    port=22
    address="$host"
fi

# A running sshd can still fail every handshake (openssh's seccomp sandbox
# under emulation does; see images/files/seccomp-shim.c). Say so here, with the
# container's logs, rather than leave spread to report a bare EOF.
if command -v ssh-keyscan >/dev/null 2>&1; then
    handshake=""
    for ((i = 0; i < 10; i++)); do
        if ssh-keyscan -T 5 -t ed25519 -p "$port" "$host" 2>/dev/null | grep -q .; then
            handshake=1
            break
        fi
        sleep 1
    done
    if [ -z "$handshake" ]; then
        docker logs "$container_name" >&2 2>&1 || true
        # A plain exit 1 has spread retry the allocation for 5 minutes; FATAL
        # does not.
        FATAL "sshd in $container_name is running but no ssh handshake completes"
    fi
fi

trap - EXIT
ADDRESS "$address"
