// Entry point for the worker's Wasm module. It is linked as a WASI reactor,
// so this never runs: the shim calls the exports that FlareMail's
// `@Event(.fetch)` and `@DurableObject` declarations generate.
