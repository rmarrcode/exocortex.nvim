#!/bin/bash
# Mirror a local project to an SSH host and rebuild its venv there.
# usage: cloud_setup.sh LOCAL_ROOT LOCAL_PYTHON|- REMOTE_BASE sync|shell|nvim SSH_ARG...
# Layout on the host: REMOTE_BASE/{<project>,.venv}
# nvim mode also installs nvim and this config there and leaves an nvim server
# running. It reads EXOCORTEX_NVIM_VERSION, EXOCORTEX_FILE (path in the
# project to open) and EXOCORTEX_SIZE (of the window, as for :set), and writes the server's socket path to EXOCORTEX_SOCK_OUT.
set -u -o pipefail
local_root=$1 python=$2 base=$3 mode=$4
shift 4
host=${!#}
remote_root=$base/$(basename "$local_root")
q() { printf '%q' "$1"; }
say() { printf '\033[1m[cloud]\033[0m %s\n' "$*"; }
steps=3 step=0
[ "$mode" = nvim ] && steps=6
begin() { step=$((step + 1)); printf '\n\033[1;36m[%d/%d]\033[0m \033[1m%s\033[0m\n' $step $steps "$*"; }
# Indent a step's output and keep a running timer under it, so that a quiet
# download can be told apart from a hang. Ends with how long the step took.
progress() {
  perl -e '
    use IO::Select; $| = 1;
    my ($t0, $buf, $n, @spin) = (time, "", 0, qw(| / - \\));
    my $sel = IO::Select->new(\*STDIN);
    my $show = sub { my $l = shift; $l =~ s/^.*\r(?=.)//; $l =~ s/\r//g; print "\r\e[K      $l\n" if $l =~ /\S/ };
    while (1) {
      if ($sel->can_read(0.5)) {
        last unless sysread(STDIN, $buf, 65536, length $buf);
        $show->($1) while $buf =~ s/^([^\n]*)\n//;
      }
      my $s = time - $t0;
      printf "\r\e[K      %s working, %d:%02d", $spin[$n++ % 4], $s / 60, $s % 60;
    }
    $show->($buf);
    my $s = time - $t0;
    printf "\r\e[K      finished in %d:%02d\n", $s / 60, $s % 60;
  '
}

fail() {
  say "FAILED: setup did not finish (see above)"
  if [ "$mode" = shell ]; then
    say "opening a plain shell instead"
    exec ssh "$@"
  fi
  exit 1
}

# Port forwards belong to the interactive shell only.
quiet=()
skip=0
for arg in "$@"; do
  if [ $skip = 1 ]; then skip=0; continue; fi
  if [ "$arg" = -L ]; then skip=1; continue; fi
  quiet+=("$arg")
done
transport="ssh"
for arg in "${quiet[@]:0:${#quiet[@]}-1}"; do transport="$transport $arg"; done

setup() {
  # No timer here: ssh may ask for a key's passphrase.
  begin "Connecting to $host"
  ssh "${quiet[@]}" "mkdir -p $(q "$remote_root") && { command -v rsync >/dev/null || { apt-get update -qq && apt-get install -y -qq rsync; } >/dev/null; }" || return 1

  begin "Copying code to $remote_root"
  echo "      git-ignored files and secrets are skipped"
  # -u keeps files that were edited more recently on the host.
  (cd "$local_root" && git ls-files -co --exclude-standard | while IFS= read -r f; do
    case "/$f" in
      *.pyc | */.env | */.env.* | *.pem | *.key | */id_rsa* | */id_ed25519*) ;;
      *) if [ -f "$f" ]; then printf '%s\n' "$f"; fi ;;
    esac
  done) | rsync -azu --files-from=- -e "$transport" "$local_root/" "$host:$remote_root/" 2>&1 | progress || return 1

  begin "Python packages in $base/.venv"
  [ "$python" = - ] && { echo "      no local venv found; skipping"; return 0; }

  local reqs version
  version=$("$python" -c 'import sys; print("%d.%d" % sys.version_info[:2])') || return 1
  reqs=$("$python" - <<'PY'
import importlib.metadata as m, json, sys
seen = {"pip", "setuptools", "wheel", "debugpy"}
print("debugpy")
for d in sorted(m.distributions(), key=lambda d: d.name.lower()):
    name = d.name.lower().replace("_", "-")
    if name in seen:
        continue
    seen.add(name)
    url = json.loads(d.read_text("direct_url.json") or "{}")
    if "vcs_info" in url:
        v = url["vcs_info"]
        print(f"{d.name} @ {v['vcs']}+{url['url']}@{v['commit_id']}")
    elif url.get("url", "").startswith("file:"):
        print(f"[cloud] skipping {d.name}: installed from a local path", file=sys.stderr)
    else:
        print(f"{d.name}=={d.version.split('+')[0]}")
PY
  ) || return 1

  printf '%s\n' "$reqs" | ssh "${quiet[@]}" "$(cat <<REMOTE
base=$(q "$base") version=$version
REMOTE
cat <<'REMOTE'
cd "$base" || exit 1
cat > requirements.wanted
{ echo "$version"; cat requirements.wanted; } > .wanted
if cmp -s .wanted .venv/.exocortex-installed; then echo "venv is up to date"; exit 0; fi
export PATH="$HOME/.local/bin:$PATH" UV_LINK_MODE=copy
if ! command -v uv >/dev/null; then
  echo "installing uv (package installer)"
  { curl -LsSf https://astral.sh/uv/install.sh || wget -qO- https://astral.sh/uv/install.sh; } 2>/dev/null | sh >/dev/null 2>&1
  command -v uv >/dev/null || pip install -q --break-system-packages uv || pip install -q uv || exit 1
fi
current=$(.venv/bin/python -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null)
if [ "$current" != "$version" ]; then uv venv --clear --python "$version" .venv || exit 1; fi
install() { uv pip install --python .venv/bin/python "$@"; }
if ! install -r requirements.wanted; then
  echo "some pins are unavailable on Linux; installing packages one at a time"
  missing=
  while IFS= read -r req; do
    echo "$req"
    install -q "$req" 2>/dev/null </dev/null && continue
    name=${req%%[= ]*}
    if install -q "$name" 2>/dev/null </dev/null; then echo "  $name: used another version than $req"
    else missing="$missing $name"; fi
  done < requirements.wanted
  [ -n "$missing" ] && echo "NOT INSTALLED (no Linux build?):$missing"
fi
.venv/bin/python -c 'import debugpy' || exit 1
cp .wanted .venv/.exocortex-installed
# is_available() is also true for GPUs this torch build cannot use, so run something.
.venv/bin/python -W ignore - <<'PY' 2>/dev/null || true
import torch
if not torch.cuda.is_available():
    print(f"torch {torch.__version__}: no GPU available, runs on CPU")
else:
    name = torch.cuda.get_device_name(0)
    try:
        (torch.ones(8, 8, device="cuda") @ torch.ones(8, 8, device="cuda")).sum().item()
        print(f"torch {torch.__version__}: GPU works ({name})")
    except Exception:
        print(f"WARNING: torch {torch.__version__} cannot run on this GPU ({name}); rent a newer one or use an older torch")
PY
REMOTE
)" 2>&1 | progress || return 1
}

# A function, because macOS's bash 3.2 expands heredocs nested in "$( )".
nvim_script() {
cat <<'REMOTE'
exec 3>&1 1>&2
dir=$HOME/.cache/exocortex
sock=$dir/$(basename "$root").sock
mkdir -p "$dir/bin" && chmod 700 "$dir" || exit 1
alive() { timeout 5 nvim --server "$sock" --remote-expr 1 >/dev/null 2>&1; }
export PATH="$HOME/.local/bin:$PATH"

if [ "$(nvim --version 2>/dev/null | head -1)" != "NVIM v$version" ]; then
  case $(uname -m) in x86_64) arch=x86_64 ;; *) arch=arm64 ;; esac
  echo "installing nvim $version"
  mkdir -p "$HOME/.local/bin" "$HOME/.local/opt" || exit 1
  url=https://github.com/neovim/neovim/releases/download/v$version/nvim-linux-$arch.tar.gz
  { curl -fsSL "$url" || wget -qO- "$url"; } | tar xz -C "$HOME/.local/opt" || exit 1
  ln -sfn "$HOME/.local/opt/nvim-linux-$arch/bin/nvim" "$HOME/.local/bin/nvim"
fi
if ! cmp -s ~/.config/nvim/lazy-lock.json "$dir/lazy-lock.json"; then
  echo "installing nvim plugins"
  cp ~/.config/nvim/lazy-lock.json "$dir/lazy-lock.wanted"
  (set -o pipefail; timeout 300 nvim --headless "+Lazy! restore" +qa 2>&1 | tee "$dir/lazy.log" | grep --line-buffered -oE 'Cloning into.*|HEAD is now at.*|.*[Ee]rror.*' | cut -c1-120
    exit "${PIPESTATUS[0]}") && mv "$dir/lazy-lock.wanted" "$dir/lazy-lock.json" || echo "some plugins did not install; see $dir/lazy.log there"
fi

if alive; then
  echo "nvim is already running there; reconnecting"
else
  rm -f "$sock"
  # Terminals in this nvim start in the project with its venv, whatever ~/.bashrc does.
  cat > "$dir/rc" <<RC
_exo_dir=\$PWD
[ -f ~/.bashrc ] && . ~/.bashrc
cd "\$_exo_dir"
[ -f "$base/.venv/bin/activate" ] && . "$base/.venv/bin/activate"
RC
  printf '#!/bin/sh\n[ $# = 0 ] && exec /bin/bash --rcfile "%s" -i\nexec /bin/bash "$@"\n' "$dir/rc" > "$dir/bin/bash"
  chmod +x "$dir/bin/bash"
  cd "$root" || exit 1
  [ -f "$file" ] || file=
  # TMUX_STARTED stops Vast.ai's ~/.bashrc from moving each terminal into tmux.
  TMUX_STARTED=1 SHELL="$dir/bin/bash" COLORTERM=truecolor LANG=C.UTF-8 \
    setsid nohup nvim --headless --listen "$sock" --cmd "set $size" --cmd "let g:exocortex_cloud = '$host'" ${file:+"$file"} </dev/null >"$dir/nvim.log" 2>&1 3>&- &
  for _ in $(seq 50); do alive && break; sleep 0.2; done
  alive || { echo "nvim did not start:"; tail -20 "$dir/nvim.log"; exit 1; }
fi
echo "$sock" >&3
REMOTE
}

start_nvim() {
  local config sock
  config=$(cd "$(dirname "$0")/../.." && pwd) || return 1
  begin "Copying the nvim config"
  ssh "${quiet[@]}" "mkdir -p ~/.config/nvim" 2>/dev/null || return 1
  rsync -az --exclude=.git --exclude=.claude --exclude=.DS_Store -e "$transport" "$config/" "$host:.config/nvim/" 2>&1 | progress || return 1

  begin "Installing nvim and its plugins"
  # The script reports on stderr; its stdout is only the socket path.
  ssh "${quiet[@]}" "$(cat <<REMOTE
version=$(q "$EXOCORTEX_NVIM_VERSION") host=$(q "$host") base=$(q "$base") root=$(q "$remote_root") file=$(q "${EXOCORTEX_FILE:-}") size=$(q "${EXOCORTEX_SIZE:-columns=160 lines=45}")
REMOTE
nvim_script
)" 2>&1 >"$EXOCORTEX_SOCK_OUT.part" | progress || return 1
  sock=$(tail -1 "$EXOCORTEX_SOCK_OUT.part")
  [ -n "$sock" ] && printf '%s\n' "$sock" > "$EXOCORTEX_SOCK_OUT"
}

setup || fail "$@"
[ "$mode" = nvim ] && { start_nvim || fail "$@"; begin "Ready: nvim is running on $host"; exit 0; }
[ "$mode" = sync ] && { say "ready"; exit 0; }
say "ready; opening a shell"
rc="[ -f ~/.bashrc ] && . ~/.bashrc; cd $(q "$remote_root"); [ -f $(q "$base")/.venv/bin/activate ] && . $(q "$base")/.venv/bin/activate"
inner="exec bash --rcfile <(printf '%s\n' $(q "$rc")) -i"
exec ssh -t "$@" "exec bash -c $(q "$inner")"
