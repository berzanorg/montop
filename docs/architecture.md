# Architecture

This page shows the architecture of `montop`.

## Efficiency

The program is as light as possible so it never slows the node.

- It sends only the changed cells and nothing when none changed
- A slow link gets fewer frames instead of a queue
- All IO goes through io_uring with about two `io_uring_enter` calls per tick
- All memory is allocated statically so nothing is allocated or freed while it runs
- A 60 s run on the test node used 173 ms of CPU and 0.9 MB of memory and sent 4.9 KB/s

## Loop

The program runs as one thread in one static binary. It ticks every 100 ms.

- `Monitor`: Runs each tick and waits for the next one
- `IO`: Makes every syscall and sends each tick's reads and socket operations through one io_uring
  ring
- `io_simulated.zig`: Fakes the kernel with the same functions so the simulator runs the same code

## Data

Each tick takes one sample of the machine and the node.

```text
/proc, /sys ─────────> Sampler ─────┐
                                    ├──> History ──> Report ──┬──> Screen ──> Terminal
monad-bft /metrics ──> Connection ──┘                         └──> JSON ────> stdout
```

- `Sampler`: Reads the kernel's files through the ring into a `Sample`
- `Connection`: Reads the node's Prometheus `/metrics` once per tick over one HTTP connection to
  `127.0.0.1`
- `History`: Stores the last 11 samples that span 1 second
- `Report`: Has every value shown in one tick with the rates computed from `History`

## Screen

The `Report` is drawn on the screen or printed as JSON.

- The screen remembers the cells the terminal shows so each frame can skip the ones that match
- `--json` prints the `Report` as one line once `History` is full, then exits

## Files

`src/` is flat. Each file imports only the files above it or files not on this list.

- `constants.zig`: Sets the limits and scales that several files use
- `io.zig`: Names what every `IO` shares and checks that the two have the same functions
- `io_linux.zig`: Makes every syscall the program runs
- `io_simulated.zig`: Fakes the kernel for the tests and the simulator
- `metrics.zig`: Parses the metrics response of `monad-bft`
- `history.zig`: Stores the samples
- `sampler.zig`: Reads the machine's files every tick
- `connection.zig`: Reads the node's metrics every tick
- `report.zig`: Builds the `Report` from `History`
- `json.zig`: Writes the `Report` as one line of JSON
- `screen.zig`: Draws the `Report` into cells and builds each frame
- `terminal.zig`: Puts the terminal in raw mode, reads its keys and writes its frames
- `monitor.zig`: Runs each tick and waits for the next one
- `main.zig`: Parses the command line, then ticks the `Monitor` until it exits
- `simulator.zig`: Runs the `Monitor` against a fake machine and node from a seed
