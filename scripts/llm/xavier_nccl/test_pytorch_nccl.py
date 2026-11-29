#!/usr/bin/env python3
"""Validate two PyTorch NCCL ranks sharing Xavier's one GPU.

Run under the Xavier GPU/build lock and thermal guard, for example:
NCCL_MULTI_RANK_GPU_ENABLE=1 NCCL_MAX_CTAS=2 python -m torch.distributed.run \
    --standalone --nproc-per-node=2 test_pytorch_nccl.py
This does not validate multi-device or multi-node communication. Owner: Xavier CUDA workflow.
"""
import datetime
import os

import torch
import torch.distributed as dist


def main():
    rank = int(os.environ["RANK"])
    world = int(os.environ["WORLD_SIZE"])
    if world != 2 or os.environ.get("NCCL_MULTI_RANK_GPU_ENABLE") != "1":
        raise RuntimeError("this check requires exactly two same-GPU ranks and explicit NCCL opt-in")
    if not dist.is_nccl_available() or not torch.cuda.is_available():
        raise RuntimeError("PyTorch NCCL and a CUDA device are required")
    with open("/proc/self/maps", encoding="utf-8") as maps:
        libraries = {line.split()[-1] for line in maps if "libtorch_cuda.so" in line}
    if len(libraries) != 1:
        raise RuntimeError(f"expected one mapped libtorch_cuda.so, got {sorted(libraries)}")
    print(f"rank={rank} libtorch_cuda={next(iter(libraries))}", flush=True)
    torch.cuda.set_device(0)
    dist.init_process_group("nccl", timeout=datetime.timedelta(seconds=90), device_id=torch.device("cuda:0"))
    try:
        for iteration in range(3):
            x = torch.arange(4096, dtype=torch.int32, device="cuda") + rank * 3 + iteration
            dist.all_reduce(x, op=dist.ReduceOp.SUM)
            expected = torch.arange(4096, dtype=torch.int32, device="cuda") * 2 + 3 + 2 * iteration
            if not torch.equal(x, expected):
                raise AssertionError(f"rank {rank}: all_reduce mismatch at iteration {iteration}")
            source = torch.full((1024,), rank + iteration * 2, dtype=torch.int32, device="cuda")
            gathered = [torch.empty_like(source) for _ in range(world)]
            dist.all_gather(gathered, source)
            for peer, actual in enumerate(gathered):
                if not torch.equal(actual, torch.full_like(actual, peer + iteration * 2)):
                    raise AssertionError(f"rank {rank}: all_gather mismatch for rank {peer} at iteration {iteration}")
            floating = torch.arange(1024, dtype=torch.float32, device="cuda") + rank + iteration
            work = dist.all_reduce(floating, op=dist.ReduceOp.SUM, async_op=True)
            work.wait()
            expected_float = torch.arange(1024, dtype=torch.float32, device="cuda") * 2 + 1 + 2 * iteration
            if not torch.equal(floating, expected_float):
                raise AssertionError(f"rank {rank}: asynchronous float all_reduce mismatch at iteration {iteration}")
            broadcast = torch.full((1024,), rank + iteration, dtype=torch.int32, device="cuda")
            dist.broadcast(broadcast, src=1)
            if not torch.equal(broadcast, torch.full_like(broadcast, 1 + iteration)):
                raise AssertionError(f"rank {rank}: broadcast mismatch at iteration {iteration}")
        torch.cuda.synchronize()
        dist.barrier(device_ids=[0])
        print(f"PASS rank={rank} torch={torch.__version__} nccl={torch.cuda.nccl.version()} "
              "same_gpu=1 int_all_reduce=3 all_gather=3 async_float_all_reduce=3 broadcast=3", flush=True)
    finally:
        dist.destroy_process_group()


if __name__ == "__main__":
    main()
