"""Optional local worker for the synthetic CI comparison. No HTTP or downloads.

Use an isolated environment with a reviewed, local MLX Clairic Flash
distribution. Its Python files are executable code. The normal test suite
does not import them.
"""

import json
import os
from pathlib import Path
import struct
import sys

os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
os.environ["TOKENIZERS_PARALLELISM"] = "false"


def reply(value, target):
    packet = json.dumps(value, allow_nan=False).encode()
    target.write(struct.pack(">I", len(packet)) + packet)
    target.flush()


def main():
    target = sys.stdout.buffer
    sys.stdout = sys.stderr
    weights = Path(sys.argv[1]).resolve(strict=True)
    if not (weights / "clairic_mlx.py").is_file():
        raise ValueError("expected local MLX weights and runtime")
    sys.path.insert(0, str(weights))
    from clairic_mlx import load, systemone

    model = load(weights)
    try:
        reply({"ready": model.model_id}, target)
        stream = sys.stdin.buffer
        while header := stream.read(4):
            size, = struct.unpack(">I", header)
            if not 0 < size <= 20_000:
                raise ValueError("out of bounds")
            request = json.loads(stream.read(size))
            if set(request) != {"fields", "state"} or not isinstance(request["state"], str):
                raise ValueError("expected text-only extraction request")
            reply(systemone(model, request), target)
    finally:
        model.close()


if __name__ == "__main__":
    main()
