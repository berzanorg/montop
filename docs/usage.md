# Usage

This page shows how to run `montop`, what each value means and what to do when it stops.

## Run

Run it on your Monad node, as any user.

- `montop`: Shows the screen, where `q` or `Ctrl-C` quits and `Ctrl-L` redraws
- `montop --json`: Prints the values as one line of JSON after 1 second, then exits
- `montop --port=9200`: Reads the metrics of `monad-bft` from port 9200 instead of 9143
- `montop version`: Prints the version, which `--json` gives as `montop_version`
- `montop --help`: Prints the help message

The screen needs a terminal from 80 x 24 up to 512 x 128 columns by rows.

> If the box borders look broken, make the terminal draw ambiguous-width characters narrow.

## Data

Each heading is a box on the screen and the start of its JSON keys. A `—` or `null` means unknown,
and `+N` is the growth since `montop` started. JSON gives sizes in bytes.

### Chain

The chain as this node sees it, from the metrics of `monad-bft`.

- `chain.name`: The name of the chain, `mainnet` or `testnet`
- `chain.block_number`: The number of the newest block the node executed
- `chain.block_time_ms`: The average time between blocks
- `chain.timeout_count`: The number of rounds that timed out
- `chain.transactions_per_second`: The number of transactions executed per second

### Node

The role, health and part in consensus of this node, from the metrics of `monad-bft`.

- `node.role`: The role of the node, `validator` or `full_node`
- `node.status`: The status of the node, `starting`, `statesync` or `live`, JSON only
- `node.version`: The version of the node
- `node.uptime_us`: The time since the node started
- `node.block_age_ms`: The time since the node executed its newest block
- `node.statesync_block_count_remaining`: The number of blocks left to sync, JSON only
- `node.block_source_count`: The number of groups sending blocks to this full node
- `node.vote_count_missed`: The number of rounds the node did not vote in
- `node.lead_percent`: The share of rounds this validator led
- `node.stake_percent`: The share of all stake this validator holds

### CPU

All CPUs of the machine, with the work of every program on it.

- `cpu.model`: The model of the CPU
- `cpu.count`: The number of online CPUs
- `cpu.busy_count`: The number of busy CPUs, each shown as 100 % on the screen
- `cpu.pressure_percent`: The share of time at least one task waited for a CPU
- `cpu.frequency_ghz`: The average speed of the CPUs while busy
- `cpu.temperature_celsius`: The temperature of the CPU

### Memory

All memory of the machine, split the way the kernel uses it.

- `memory.size_total`: The total memory
- `memory.size_used`: The memory in use, without cache and hugepages
- `memory.size_huge`: The memory set aside for hugepages
- `memory.size_cache`: The cache the kernel can free when needed
- `memory.size_free`: The unused memory
- `memory.swap_size_total`: The size of swap
- `memory.swap_size_used`: The swap in use

### Triedb

The disk that holds the state of the chain. Its size comes from the node, its reads and writes
from the kernel.

- `triedb.disk_size_total`: The size of the Triedb disk
- `triedb.disk_size_used`: The space in use on the Triedb disk
- `triedb.read_operations_per_second`: The number of reads per second on the Triedb disk
- `triedb.read_latency_us`: The average time of one read
- `triedb.write_bytes_per_second`: The bytes written per second to the Triedb disk

### Network

The network interface the machine uses to reach the internet, chosen when `montop` starts.

- `network.interface_name`: The name of the network interface, like `eth0`
- `network.in_bytes_per_second`: The bytes received per second
- `network.out_bytes_per_second`: The bytes sent per second
- `network.peer_count_known`: The number of peers the node knows
- `network.packet_count_lost`: The number of packets lost by the interface, the kernel or the node

### Services

One row per running Monad systemd service, busiest first, and an `others` row for everything else
on the machine.

- `services[].unit`: The name of the systemd unit, like `monad-bft`
- `services[].cpu_busy_count`: The number of CPUs the service keeps busy
- `services[].pin_count`: The number of CPUs the service is pinned to
- `services[].memory_size_used`: The memory the service uses
- `services[].memory_size_cache`: The cache of the service that the kernel can free when needed
- `services[].thread_count`: The number of threads the service runs
- `others.cpu_busy_count`: The number of CPUs the rest of the machine keeps busy
- `others.memory_size_used`: The memory the rest of the machine uses
- `others.thread_count`: The number of threads the rest of the machine runs, kernel threads too

## Errors

On an error, `montop` prints `error:` and a message, then exits with the status below.

| Status | Message | Fix |
|---|---|---|
| 1 | `unexpected argument: '--jsn'` | Fix the argument, see `montop --help` |
| 1 | `standard output is not a terminal; use --json` | Add `--json`, or drop the pipe |
| 2 | `io_uring is unavailable` | Ask root to set `kernel.io_uring_disabled` to 0 |
| 3 | `write failed` | Check the output, then start again |
| 4 | `no controlling terminal; use --json` | Run it in a terminal, or add `--json` |
| 5 | `not in the foreground` | Run it without `&` |
| 6 | `terminal lost` | Reconnect, then start again |
| 7 | `out of resources` | Raise `ulimit -n`, or free memory |
