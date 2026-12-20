# nix-rattle

A Nix flake that builds [Rattle](https://github.com/anthropics/rattle) from source on nixpkgs 26.11. It runs upstream's `rattle/bootstrap.sh` schedule, split into cached derivations, and installs upstream's agent skills.

Only `x86_64-linux` is supported, because upstream targets x86-64 Linux with musl alone.

## Packages

| Package | Contents |
|---|---|
| `rattle` (default) | `bin/rattle`, and the agent skills in `share/rattle/skills/{antt,rattle}` |
| `antt` | `bin/antt`, the AnTT proof checker. The `antt` skill runs it. |
| `rattle-stage1` | `bin/bootstrap`, the first compiler. Only `rattle` needs it. |

## Build

```sh
nix build github:sei40kr/nix-rattle
```

## Use the binary cache

[nix-rattle.cachix.org](https://app.cachix.org/cache/nix-rattle) holds the packages, so you can skip the bootstrap. The flake's `nixConfig` names the cache, and Nix asks whether to use it on the first build. If your user is not in `trusted-users`, add the cache to your system configuration instead:

```nix
nix.settings = {
	extra-substituters = [ "https://nix-rattle.cachix.org" ];
	extra-trusted-public-keys = [ "nix-rattle.cachix.org-1:DLpG0L2o4KSKXXYTeS3gtrqdlobe1C5M1LgXzyFCzrc=" ];
};
```

To push new builds to the cache, you need a write token for it:

```sh
nix build .#antt .#rattle-stage1 .#rattle --no-link --print-out-paths | nix run nixpkgs#cachix -- push nix-rattle
```

## Use the agent skills

The skills follow the Agent Skills format. Link each folder into your agent's skills folder. For Claude Code:

```sh
mkdir -p ~/.claude/skills
ln -s "$(nix build --print-out-paths --no-link github:sei40kr/nix-rattle)"/share/rattle/skills/* ~/.claude/skills/
```

The skills cite paths in the upstream repository, such as `rattle/docs/GUIDE.md`, so keep a checkout of it at hand.

## Bootstrap stages

The Rattle compiler is written in Rattle. Stage 1 is the only stage that another compiler builds: AnTT runs a small Rattle compiler, written in AnTT, on the real compiler's source. From stage 2 on, each stage's compiler compiles the same source again.

| Stage | Built by | Source | Result | Derivation |
|---|---|---|---|---|
| 0 | Cargo | `antt/` | AnTT | `antt` |
| 1 | AnTT | `compiler/cli/bootstrap` | A slow compiler without the prover | `rattle-stage1` |
| 2 | Stage 1 | `compiler/cli/rattle` | The full compiler, linked to the AnTT and musl image | `rattle-unwrapped` |
| 3 | Stage 2 | `compiler/cli/rattle` | A dev build, fast enough to run O3 | `rattle-unwrapped` |
| 4 | Stage 3 | `compiler/cli/rattle` | An O3 build, guided by the checked-in `compiler/cli/rattle/profile.txt` | `rattle-unwrapped` |
| 5 | Stage 4 | `compiler/cli/rattle` | Another O3 build. The build fails unless it equals stage 4 byte for byte. | `rattle-unwrapped`, in its `checkPhase` |

Stages 4 and 5 compile the same source with the same options. Only the compiler that runs differs: a dev build for stage 4, and an O3 build for stage 5. Equal outputs show that O3 did not miscompile the compiler, and that the build is deterministic. `bin/rattle` is the stage 4 executable, which stage 5 checks. To skip stage 5, build `rattle.unwrapped.overrideAttrs { doCheck = false; }`.

## Caching

Each derivation reads a filtered copy of the source, so a change upstream rebuilds only the derivations that read it.

| Derivation | Rebuilds when |
|---|---|
| `antt-deps` (crane) | `antt/Cargo.lock` changes, or a folder is added to or removed from the Cargo source |
| `antt` | `antt-deps` or a file of the Cargo source changes: `antt/crates`, `antt/kernels`, `antt/tools/agda2antt`, `antt/third_party`, and the allocator under `rattle/bootstrap/image` |
| `rattle-stage1` | `antt` or any other file changes, except in `antt/mathlib`, `antt/fixtures`, `antt/bench`, `rattle/tests`, `rattle/examples` and `skills` |
| `rattle-unwrapped` | `rattle-stage1` or a file that `rattle-stage1` reads changes |
| `rattle` | `rattle-unwrapped` or `skills` changes. It only links the two together. |

A change to the compiler's source rebuilds every stage. Each stage's compiler comes from the stage before it, and every stage writes a hash of all compiler sources into its output.

The flake doesn't use mold or sccache. Upstream's `bootstrap/for-musl.sh` sets the linker to `rust-lld`, and stage 5 checks the bytes that it links. sccache keeps no cache between builds inside the Nix sandbox. The `antt-deps` derivation does that job.

## Update Rattle

```sh
nix flake update rattle-src
```

## Trust

No theorem covers `bin/rattle`. It statically links AnTT, and the bootstrap builds it without checking proofs. Read upstream's [threat model](https://github.com/anthropics/rattle/blob/main/rattle/docs/THREAT_MODEL.md) before you rely on it.
