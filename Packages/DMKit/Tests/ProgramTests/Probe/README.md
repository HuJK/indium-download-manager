# The probe

One plug-in, written once for each environment, that does everything a program can do with the app: `js/` (a script), `wasm/`
(a component, Rust), `go/` (a component, Go), `linux/` (a container's daemon, Go). The address of a task is the name of what it does,
`probe://subtask/x`; what came of it, it keeps with `report.save`. `ProgramTests` runs all of them and wants the same from
each: from a program for one task and from a daemon.

`wasm/*.wasm` are made by `wasm/build.sh`: `probe-task` and `probe-daemon` for WASI 0.3, `probe-two` with 0.2 underneath. `go/probe.wasm`
is made by `go/build.sh`, and has both.
