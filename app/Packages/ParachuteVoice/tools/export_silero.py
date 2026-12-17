"""Exports the 16 kHz Silero VAD (v6, MIT) weights for the native Swift port in SileroVAD.swift.

    export_silero.py [--out Sources/ParachuteVoice/Resources/silero_vad_16k.bin] [--reference WAV --reference-out FILE]

Needs `torch` and `silero-vad` (pip). Writes:
  - the weights as little-endian float32, in the fixed order SileroVAD.swift reads, after an 8-byte header
    ("SVAD", uint32 float count);
  - optionally, a reference file for the Swift test: uint32 chunk count, the input chunks (512 floats each), then the
    PyTorch probability for every chunk (float32).
"""

from __future__ import annotations

import argparse
import os
import struct
from pathlib import Path

import numpy as np
import torch

ORDER = [
    "stft.forward_basis_buffer",            # (258, 1, 256)
    "encoder.0.reparam_conv.weight", "encoder.0.reparam_conv.bias",   # (128, 129, 3)
    "encoder.1.reparam_conv.weight", "encoder.1.reparam_conv.bias",   # (64, 128, 3)  stride 2
    "encoder.2.reparam_conv.weight", "encoder.2.reparam_conv.bias",   # (64, 64, 3)   stride 2
    "encoder.3.reparam_conv.weight", "encoder.3.reparam_conv.bias",   # (128, 64, 3)
    "decoder.rnn.weight_ih", "decoder.rnn.weight_hh",                 # (512, 128) each
    "decoder.rnn.bias_ih", "decoder.rnn.bias_hh",                     # (512,) each
    "decoder.decoder.2.weight", "decoder.decoder.2.bias",             # (1, 128, 1), (1,)
]


def load_jit():
    import silero_vad
    path = os.path.join(os.path.dirname(silero_vad.__file__), "data", "silero_vad.jit")
    return torch.jit.load(path)


def main() -> None:
    here = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", type=Path, default=here / "Sources/ParachuteVoice/Resources/silero_vad_16k.bin")
    parser.add_argument("--reference", type=Path, help="16 kHz mono wav to compute reference probabilities on")
    parser.add_argument("--reference-out", type=Path, default=here / "Tests/ParachuteVoiceTests/Resources/silero_reference.bin")
    args = parser.parse_args()

    model = load_jit()
    sd = {k.removeprefix("_model."): v for k, v in model.state_dict().items() if k.startswith("_model.")}
    arrays = [sd[name].detach().float().numpy().astype("<f4").ravel() for name in ORDER]
    flat = np.concatenate(arrays)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with open(args.out, "wb") as f:
        f.write(b"SVAD" + struct.pack("<I", flat.size))
        f.write(flat.tobytes())
    print(f"wrote {flat.size} floats to {args.out}")

    if args.reference:
        import wave
        with wave.open(str(args.reference)) as w:
            assert w.getframerate() == 16000 and w.getnchannels() == 1 and w.getsampwidth() == 2, "need 16 kHz mono 16-bit"
            pcm = np.frombuffer(w.readframes(w.getnframes()), dtype="<i2")
        x = torch.from_numpy(pcm.astype(np.float32) / 32768.0)
        n = x.numel() // 512
        model.reset_states()
        probs = []
        with torch.no_grad():
            for i in range(n):
                probs.append(float(model(x[i * 512:(i + 1) * 512].unsqueeze(0), 16000)))
        args.reference_out.parent.mkdir(parents=True, exist_ok=True)
        with open(args.reference_out, "wb") as f:
            f.write(struct.pack("<I", n))
            f.write(x[: n * 512].numpy().astype("<f4").tobytes())
            f.write(np.array(probs, dtype="<f4").tobytes())
        print(f"wrote {n} reference chunks to {args.reference_out}; max prob {max(probs):.3f}")


if __name__ == "__main__":
    main()
