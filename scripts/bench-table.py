"""Prints markdown tables from the benchmark JSON files in benchmarks/."""
import json
import os
import sys

folder = sys.argv[1] if len(sys.argv) > 1 else "benchmarks"
order = ["1cpu-1024mb", "1cpu-2048mb", "1cpu-4096mb", "2cpu-1024mb", "2cpu-2048mb", "2cpu-4096mb", "2cpu-1024mb-debug"]
steps = [
    ("cold boot to first command", "Cold boot to first command"),
    ("command round trip (true)", "Command round trip"),
    ("resume to first command", "Resume to first command"),
    ("shut down", "Shut down"),
    ("checkpoint", "Checkpoint"),
    ("restore checkpoint", "Restore checkpoint"),
    ("reset to first command", "Reset to first command"),
    ("copy in 100 MB", "Copy in 100 MB"),
    ("copy out 100 MB", "Copy out 100 MB"),
]
memory = [
    ("idle after boot", "Idle after boot"),
    ("after writing 512 MB in the guest", "After the guest writes 512 MB"),
    ("after freeing it in the guest", "After the guest frees it"),
    ("paused", "Paused"),
    ("after shutdown", "After shutdown"),
]
results = {name: json.load(open(os.path.join(folder, name + ".json"))) for name in order
           if os.path.exists(os.path.join(folder, name + ".json"))}


def label(name):
    r = results[name]
    return f"{r['cpus']} vCPU, {r['memoryMiB'] // 1024} GB" + (", debug kernel" if "debug" in name else "")


names = list(results)
header = "| | " + " | ".join(label(n) for n in names) + " |\n|---|" + "---|" * len(names)
print("**Seconds, median (p95), 20 runs each:**\n")
print(header)
for key, title in steps:
    cells = [f"{results[n]['times'][key]['median']:.3f} ({results[n]['times'][key]['p95']:.2f})" for n in names]
    print(f"| {title} | " + " | ".join(cells) + " |")
print("\n**The VM's memory on the Mac, MB (median physical footprint):**\n")
print(header)
for key, title in memory:
    cells = [f"{results[n]['memoryFootprintMiB'][key]['median']:.0f}" for n in names]
    print(f"| {title} | " + " | ".join(cells) + " |")
