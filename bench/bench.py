import argparse
import json
import statistics
import subprocess
import sys
import time

MATRIX_N = 8192
MATMUL_WARMUP = 10
MATMUL_ROUNDS = 100
COPY_BYTES = 1 << 30
COPY_WARMUP = 3
COPY_ROUNDS = 20
TRANSFER_BYTES = 1 << 28
TRANSFER_WARMUP = 2
TRANSFER_ROUNDS = 10
SMI_TIMEOUT_S = 30


def now_ms():
    return int(time.time() * 1000)


def summary(samples, digits):
    if not samples:
        return {"median": None, "cv_percent": None, "samples": []}
    mean = statistics.fmean(samples)
    cv = (statistics.pstdev(samples) / mean * 100.0) if (len(samples) > 1 and mean > 0) else None
    return {
        "median": round(statistics.median(samples), digits),
        "cv_percent": None if cv is None else round(cv, 3),
        "samples": [round(x, digits + 2) for x in samples],
    }


def read_smi():
    out = {"name": None, "memory_total_mib": None, "driver_version": None}
    try:
        done = subprocess.run(
            [
                "nvidia-smi",
                "--query-gpu=name,memory.total,driver_version",
                "--format=csv,noheader,nounits",
            ],
            capture_output=True,
            text=True,
            timeout=SMI_TIMEOUT_S,
            check=False,
        )
        first = (done.stdout or "").strip().splitlines()
        if done.returncode == 0 and first:
            parts = [p.strip() for p in first[0].split(",")]
            if len(parts) >= 3:
                out["name"] = parts[0]
                out["memory_total_mib"] = int(float(parts[1])) if parts[1] else None
                out["driver_version"] = parts[2]
        else:
            out["error"] = f"nvidia-smi exit {done.returncode}"
    except Exception as e:
        out["error"] = type(e).__name__
    return out


def time_rounds(torch, fn, warmup, rounds):
    for _ in range(warmup):
        fn()
    torch.cuda.synchronize()
    elapsed = []
    for _ in range(rounds):
        start = torch.cuda.Event(enable_timing=True)
        end = torch.cuda.Event(enable_timing=True)
        start.record()
        fn()
        end.record()
        end.synchronize()
        elapsed.append(start.elapsed_time(end))
    return elapsed


def measure_matmul(torch):
    shape = (MATRIX_N, MATRIX_N)
    x = torch.randn(shape, device="cuda", dtype=torch.bfloat16)
    y = torch.randn(shape, device="cuda", dtype=torch.bfloat16)
    z = torch.empty(shape, device="cuda", dtype=torch.bfloat16)
    return time_rounds(torch, lambda: torch.matmul(x, y, out=z), MATMUL_WARMUP, MATMUL_ROUNDS)


def measure_device_copy(torch):
    src = torch.empty(COPY_BYTES, dtype=torch.uint8, device="cuda")
    dst = torch.empty_like(src)
    return time_rounds(torch, lambda: dst.copy_(src), COPY_WARMUP, COPY_ROUNDS)


def measure_transfers(torch):
    host = torch.empty(TRANSFER_BYTES, dtype=torch.uint8, pin_memory=True)
    dev = torch.empty(TRANSFER_BYTES, dtype=torch.uint8, device="cuda")
    h2d = time_rounds(
        torch, lambda: dev.copy_(host, non_blocking=True), TRANSFER_WARMUP, TRANSFER_ROUNDS
    )
    d2h = time_rounds(
        torch, lambda: host.copy_(dev, non_blocking=True), TRANSFER_WARMUP, TRANSFER_ROUNDS
    )
    return h2d, d2h


def throughput(numerator, samples_ms):
    return [numerator / (v / 1000.0) for v in samples_ms if v > 0]


def run_gpu_steps(torch, out):
    out["versions"]["torch"] = torch.__version__
    out["versions"]["cuda"] = torch.version.cuda
    try:
        out["versions"]["cudnn"] = torch.backends.cudnn.version()
    except Exception:
        out["versions"]["cudnn"] = None

    init_started = time.perf_counter()
    out["cuda_available"] = bool(torch.cuda.is_available())
    if not out["cuda_available"]:
        out["error"] = "CUDA is not available to torch"
        return
    out["device"] = torch.cuda.get_device_name(0)
    torch.zeros(1, device="cuda")
    torch.cuda.synchronize()
    out["cuda_init_ms"] = round((time.perf_counter() - init_started) * 1000.0, 3)
    out["t4_cuda_found_ms"] = now_ms()

    probe = torch.ones((1024, 1024), device="cuda")
    torch.matmul(probe, probe)
    torch.cuda.synchronize()
    out["t5_first_compute_ms"] = now_ms()
    del probe

    torch.cuda.reset_peak_memory_stats()

    matmul_ms = measure_matmul(torch)
    out["matmul_ms"] = [round(v, 4) for v in matmul_ms]
    out["bf16_tflops"] = summary([v / 1e12 for v in throughput(2.0 * MATRIX_N**3, matmul_ms)], 2)

    copy_ms = measure_device_copy(torch)
    out["device_memory_copy_gb_s"] = summary(
        [v / 1e9 for v in throughput(2.0 * COPY_BYTES, copy_ms)], 1
    )

    h2d_ms, d2h_ms = measure_transfers(torch)
    out["h2d_gb_s"] = summary([v / 1e9 for v in throughput(TRANSFER_BYTES, h2d_ms)], 2)
    out["d2h_gb_s"] = summary([v / 1e9 for v in throughput(TRANSFER_BYTES, d2h_ms)], 2)

    out["peak_gpu_memory_gib"] = round(torch.cuda.max_memory_allocated() / float(1 << 30), 3)
    out["ok"] = True


def main():
    started = now_ms()
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--instance", type=int, required=True)
    parser.add_argument("--run-tag", required=True)
    args, _ = parser.parse_known_args()

    smi = read_smi()
    out = {
        "run_tag": args.run_tag,
        "instance": args.instance,
        "ok": False,
        "error": None,
        "t3_bench_started_ms": started,
        "t4_cuda_found_ms": None,
        "t5_first_compute_ms": None,
        "cuda_available": None,
        "device": None,
        "nvidia_smi": smi,
        "versions": {
            "python": sys.version.split()[0],
            "torch": None,
            "cuda": None,
            "cudnn": None,
            "driver": smi.get("driver_version"),
        },
        "settings": {
            "matrix_n": MATRIX_N,
            "warmup": MATMUL_WARMUP,
            "rounds": MATMUL_ROUNDS,
            "copy_bytes": COPY_BYTES,
            "copy_warmup": COPY_WARMUP,
            "copy_rounds": COPY_ROUNDS,
            "transfer_bytes": TRANSFER_BYTES,
            "transfer_warmup": TRANSFER_WARMUP,
            "transfer_rounds": TRANSFER_ROUNDS,
        },
    }
    wall_started = time.perf_counter()
    try:
        import torch

        run_gpu_steps(torch, out)
    except Exception as e:
        out["error"] = f"{type(e).__name__}: {str(e)[:200]}"
    out["total_s"] = round(time.perf_counter() - wall_started, 2)
    sys.stdout.write(json.dumps(out, separators=(",", ":")) + "\n")
    sys.stdout.flush()


if __name__ == "__main__":
    main()
