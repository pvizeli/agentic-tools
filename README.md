# sbx-t3

`sbx-t3.sh` creates Docker sandbox environments for T3 Code and exposes them over Tailscale Serve. Each sandbox contains T3 Code, Claude Code, and Codex in an isolated, mountless shell environment with no host project directory mounted.

The script:

- Creates a plain Docker sandbox with a root disk of 50 GB by default.
- Installs T3 Code, Claude Code, and Codex through official installers.
- Starts `t3 serve --lan` automatically whenever the sandbox starts.
- Publishes the T3 server to a host-only local port.
- Creates a Tailscale HTTPS endpoint for access from another device on your tailnet.
- Saves sandbox names, local ports, Tailnet ports, workload, disk sizes, and explicit memory limits in `~/.sbx-t3.conf`.

Projects live inside the sandbox. Push changes to GitHub regularly because `--cleanup` permanently deletes the sandbox and its home directory.

## Requirements

- Linux with Docker and Docker Sandboxes (`sbx`)
- KVM enabled and the current user in the `kvm` group
- Tailscale installed and connected
- `curl`
- `sudo` access for the one-time Tailscale operator setup
- GitHub CLI (`gh`), logged in with `gh auth login`, for `--init`

Example installation commands on Debian/Ubuntu:

```bash
sudo apt-get update
sudo apt-get install -y curl docker-sbx
sudo usermod -aG kvm "$USER"
```

Install Tailscale from [tailscale.com/download](https://tailscale.com/download), then connect the host:

```bash
sudo tailscale up
```

Log out and back in after adding the KVM group, so the new group membership takes effect.

## Quick start

1. Make the script executable:

   ```bash
   chmod +x sbx-t3.sh
   ```

2. Create a named sandbox:

   ```bash
   ./sbx-t3.sh --create --name dev
   ```

   This creates a 50 GB mountless sandbox, starts T3, publishes a local port, and configures Tailscale Serve.

3. If you need GitHub credentials for Git or `gh` inside this sandbox, run this on the host:

   ```bash
   ./sbx-t3.sh --init --name dev
   ```

4. Pair a phone or laptop:

   ```bash
   ./sbx-t3.sh --pair --name dev
   ```

5. Open the HTTPS URL printed by the script. It has the form:

   ```text
   https://<tailscale-hostname>:8443
   ```

## Commands

### Initialize the host

```bash
./sbx-t3.sh --init --name NAME  # one existing sandbox
./sbx-t3.sh --init              # global
```

Run this on the host after signing in with `gh auth login`. Use `--name` (or `-n`) to scope the token to one existing sandbox, including when global credentials fail for that sandbox. Docker documents that global service secrets apply to existing local sandboxes and that a sandbox-specific secret takes precedence. [Docker credential documentation](https://docs.docker.com/sandboxes-cli/configuration/credentials/#limit-a-secret-to-one-sandbox)

You can rerun the same command after rotating your token. After `--recreate`, run the sandbox-scoped command again if you used it, because sandbox-scoped secrets are lost when the old sandbox is removed.

### Create or start a sandbox

```bash
./sbx-t3.sh --create --name NAME [--disk SIZE] [--memory SIZE]
./sbx-t3.sh --name NAME  # start an existing sandbox
```

Example:

```bash
./sbx-t3.sh --create -n dev -d 100g -m 8g
```

Use `--create` when the sandbox is missing. If it already exists, the script starts it. The root disk defaults to `50g`. For a new sandbox, pass `--memory 8g` (short form `-m 8g`) to set its RAM limit. The minimum is `512m`. If you omit the flag and there is no saved limit, Docker Sandbox uses its default. [Docker `sbx create` reference](https://docs.docker.com/reference/cli/sbx/create/)

### Start every configured sandbox

Useful after a host reboot:

```bash
./sbx-t3.sh --all
```

### Pair a device

```bash
./sbx-t3.sh --pair --name NAME
```

This runs `t3 pair` interactively inside the sandbox.

### Update T3, Claude Code and Codex

```bash
./sbx-t3.sh --update              # every sandbox in the config, one after another
./sbx-t3.sh --update --name NAME  # one sandbox
```

For each sandbox, the script:

1. Starts the sandbox if it is stopped.
2. Stops T3.
3. Runs the official T3 Code, Claude Code, and Codex installers again inside the sandbox. If one installer fails, the others still run.
4. Starts T3 again, even if an installer failed, and checks that it answers on its local port.
5. Prints the tool versions from before and after the update.

The sandbox, its files, ports, and Tailscale URL stay the same. T3 is down for the time the installers take, and open T3 sessions reconnect afterwards. Running agent tasks in that sandbox are interrupted.

During a rolling update, a failed sandbox does not stop the rest. The command exits with a non-zero status if any sandbox failed.

`--recreate` also installs the latest tools, but it replaces the whole sandbox. Use `--update` when only the tools need refreshing.

### Recreate a sandbox while keeping its data

```bash
./sbx-t3.sh --recreate --name NAME [--disk SIZE] [--memory SIZE]
```

Recreation replaces the sandbox but preserves the sandbox user's home directory, including projects, T3 data and pairings, Claude and Codex settings, logins, and Git configuration.

Tools, apt packages, Docker images and volumes, files outside the home directory, and sandbox-scoped `sbx` secrets are not preserved. A host backup is written to:

```text
~/.local/share/sbx-t3/backups/
```

For a disk resize, use:

```bash
./sbx-t3.sh --resize --name NAME --disk 100g
```

A recreation cannot reduce the disk below its current size.

To change the memory limit of an existing sandbox, recreate it:

```bash
./sbx-t3.sh --recreate --name NAME --memory 12g
```

Recreation interrupts running tasks and preserves the sandbox user's home directory. Both `--recreate` and `--resize` reuse the saved memory limit when you omit `--memory`.

### List sandboxes

```bash
./sbx-t3.sh --list
```

The list includes the sandbox name, local port, Tailnet port, workload, disk size, and the memory limit saved by the script. A dash means the script has no saved limit.

### Delete a sandbox

```bash
./sbx-t3.sh --cleanup --name NAME
```

The script asks for the sandbox name before deleting it. Cleanup removes:

- The sandbox and all files inside it
- Its host port publication
- Its Tailscale Serve route
- Its entry in `~/.sbx-t3.conf`

Push work to a remote repository before cleanup.

## Configuration and ports

The script stores its configuration in `~/.sbx-t3.conf` by default:

```text
# sbx-t3: name local_port tailnet_port workload disk [memory]
dev 13773 8443 shell 50g 8g
```

Set a different config file with:

```bash
export SBX_T3_CONFIG=/path/to/sbx-t3.conf
```

Port pairs are assigned automatically:

- Local host ports start at `13773`
- Tailscale HTTPS ports start at `8443`

Ports are kept when a sandbox is recreated. The script uses `127.0.0.1:<local-port>` on the host and forwards the Tailnet HTTPS port to it.

## Sandbox layout

The sandbox user's home directory contains the T3 configuration and application data, projects, agent logins, and Git configuration. Projects live in:

```text
~/workspace
```

T3 starts with its working directory set to `~/workspace`.

T3 is served on port `3773` inside the sandbox. The script publishes that port to the host as an automatically assigned local port and exposes it through Tailscale.

## Authentication

After creating a sandbox, log in from T3 under:

- **Settings -> Providers** for agent accounts
- **Settings -> Source control** for GitHub

The T3, Claude, and Codex logins survive normal stop/start operations and `--recreate`. They are deleted by `--cleanup`.

Git credentials are separate from T3's source-control token. To give Git a GitHub token through the `sbx` secret proxy, run either command on the host:

```bash
./sbx-t3.sh --init --name NAME
# or directly:
sbx secret set github --sandbox NAME -t "$(gh auth token)"
```

## Reboot behavior

The Docker sandbox kit includes a startup hook that starts T3 whenever the sandbox boots. To start all configured sandboxes after a host reboot, run:

```bash
./sbx-t3.sh --all
```

You can add it to crontab:

```cron
@reboot sleep 60 && /absolute/path/to/sbx-t3.sh --all >> ~/sbx-t3.log 2>&1
```

## Troubleshooting

Check prerequisites and the sandbox directly:

```bash
sudo tailscale status
sbx ls
sbx exec -it dev -- bash
```

Inspect the T3 server log inside the sandbox:

```bash
sbx exec dev -- sh -c 'tail -n 30 "$HOME/t3-serve.log"'
```

For sandbox recreation failures or backup locations:

```bash
ls -lh ~/.local/share/sbx-t3/backups/
```

## License

See [LICENSE](LICENSE).
