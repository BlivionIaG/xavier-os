#!/usr/bin/env python3
"""Check numerical grouped convolution training with native cuDNN dispatch.

Run on the R36 Xavier using validate_pytorch_cudnn.sh. Owner: Xavier OS.
"""
import argparse
import json
import os
from pathlib import Path
import re

import torch
import torch.nn.functional as F


CUDNN = Path('/usr/local/cuda-12.6/lib64').resolve()
MARKER = 'apiLog: type=json; val='
MODES = {'CONV_FORWARD', 'CONV_BWD_DATA', 'CONV_BWD_FILTER'}


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def values(shape, multiplier, modulus):
    count = 1
    for n in shape:
        count *= n
    return ((torch.arange(count) * multiplier % modulus - modulus // 2) / 32).reshape(shape)


def run(mode):
    torch.set_num_threads(2)
    require(torch.version.cuda == '12.6' and torch.cuda.get_device_capability() == (7, 2),
            'requires a CUDA 12.6 wheel and Xavier sm_72')
    print(f'torch={torch.__version__} source={torch.__file__}', flush=True)
    enabled = mode != 'control'
    dtype = torch.float16 if mode == 'fp16' else torch.float32
    layout = torch.channels_last if mode == 'fp16' else torch.contiguous_format
    x = values((2, 8, 19, 17), 13, 61).requires_grad_()
    w = values((12, 4, 3, 2), 9, 29).requires_grad_()
    params = dict(stride=(2, 1), padding=(1, 2), dilation=(1, 2), groups=2)
    y = F.conv2d(x, w, **params)
    dy = values(y.shape, 17, 41)
    reference = (y.detach(), *torch.autograd.grad(y, (x, w), dy))
    gx, gw = (t.detach().to(device='cuda', dtype=dtype, memory_format=layout).requires_grad_() for t in (x, w))
    g_dy = dy.to(device='cuda', dtype=dtype, memory_format=layout)

    if enabled:
        require(torch.backends.cudnn.is_available() and torch.backends.cudnn.version() == 91002,
                'expected cuDNN 9.10.2')
    with torch.backends.cudnn.flags(enabled=enabled, benchmark=False, deterministic=True, allow_tf32=False):
        stream = torch.cuda.Stream()
        stream.wait_stream(torch.cuda.current_stream())
        with torch.cuda.stream(stream):
            out = F.conv2d(gx, gw, **params)
            grad_x, grad_w = torch.autograd.grad(out, (gx, gw), g_dy)
        stream.synchronize()

    for label, actual, expected in zip(('forward', 'input-gradient', 'filter-gradient'),
                                       (out, grad_x, grad_w), reference):
        actual = actual.cpu().float()
        rounded = expected.to(dtype).float()
        # Inputs are exactly representable by both types; compare with the CPU
        # result converted to the GPU output type, including its rounding.
        torch.testing.assert_close(actual, rounded, rtol=0, atol=0)
        print(f'PASS {mode} {label}: {actual.numel()} values agree with CPU', flush=True)
    require(out.is_contiguous(memory_format=layout), f'unexpected output layout: {out.stride()}')

    trace = Path(os.environ['CUDNN_LOGDEST_DBG'])
    text = trace.read_text() if trace.is_file() else ''
    executes = re.findall(r'function cudnnBackendExecute\(\) called:', text)
    # cuDNN appends text to its single-line JSON record.
    decode = json.JSONDecoder().raw_decode
    graphs = [decode(line.split(MARKER, 1)[1])[0]['operationGraph']
              for line in text.splitlines() if MARKER in line]
    modes = {g.get('finalizeMode') for g in graphs} & MODES
    if enabled:
        require(modes == MODES and len(executes) >= 3, f'incomplete native cuDNN graph execution: {modes}, {len(executes)} traces')
        # Check paths in the actual process, not the installed package names.
        libs = {Path(line.split(maxsplit=5)[5]).resolve()
                for line in Path('/proc/self/maps').read_text().splitlines() if '/libcudnn' in line}
        require(libs and all(p.is_relative_to(CUDNN) for p in libs), f'unexpected cuDNN libraries: {libs}')
        expected_dtype = 'CUDNN_DATA_HALF' if dtype == torch.float16 else 'CUDNN_DATA_FLOAT'
        for kind in MODES:
            require(any(g.get('finalizeMode') == kind and any(
                t.get('dataType') == expected_dtype and t.get('dim') == list(gx.shape)
                and t.get('stride') == list(gx.stride()) for t in g['tensors']) for g in graphs),
                f'{kind} did not use the expected input shape/type/strides')
        print(f'PASS {mode} cuDNN traces: {", ".join(sorted(modes))}, all libraries under {CUDNN}', flush=True)
    else:
        require(not executes and not modes, 'cuDNN-disabled control unexpectedly executed cuDNN')
        print('PASS control: no cuDNN convolution graph or execution trace', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=('fp32', 'fp16', 'control'))
    run(parser.parse_args().mode)
