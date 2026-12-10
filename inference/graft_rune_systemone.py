#!/usr/bin/env python3
"""Add llama.cpp decision metadata and a named `systemone` template to the Rune GGUF.

Adapted from waseigo/elephant-1-decision-GGUF graft_decision_metadata.py.
No weights are changed; only GGUF metadata is added.

Rune (Gemma 4) specifics:
- arch is gemma4
- decision.type = openjev (headless readout: LM logits of option letters)
- decision.temperature.* = 2.0 (Rune's calibrated temperature, Livesport README)
- NO attention.causal change: Rune is a causal Gemma 4 model and its decision
  protocol is a standard causal forward pass (unlike elephant-1's
  block-bidirectional base, which needed causal=false).

Usage:
    python3 graft_rune_systemone.py SRC.gguf rune-systemone.jinja OUT.gguf

Requires: gguf >= 0.19
"""
import sys
from collections import Counter
import gguf
from gguf import GGUFValueType

SKIP = {"GGUF.version", "GGUF.tensor_count", "GGUF.kv_count", "general.architecture"}
ARCH = "gemma4"
TEMP = 2.0


def main(src_path: str, tmpl_path: str, out_path: str) -> None:
    template = open(tmpl_path, encoding="utf-8").read()

    src = gguf.GGUFReader(src_path)
    arch = src.fields["general.architecture"].contents()
    assert arch == ARCH, f"expected arch {ARCH}, got {arch}"

    writer = gguf.GGUFWriter(out_path, ARCH)

    for key, field in src.fields.items():
        if key in SKIP:
            continue
        vtype = field.types[0]
        sub = field.types[1] if len(field.types) > 1 else None
        writer.add_key_value(key, field.contents(), vtype, sub)

    # named template used by llama.cpp's /v1/systemone
    writer.add_chat_template([{"name": "systemone", "template": template}])

    # headless readout == llama.cpp OPENJEV (label-token LM logits)
    writer.add_key_value(f"{ARCH}.decision.type", "openjev", GGUFValueType.STRING)
    for qtype in ("choice", "score", "noul"):
        writer.add_key_value(f"{ARCH}.decision.temperature.{qtype}", TEMP, GGUFValueType.FLOAT32)

    # quantized tensors are copied as raw bytes: raw_shape is the byte shape
    for t in src.tensors:
        writer.add_tensor(t.name, t.data, raw_shape=t.data.shape, raw_dtype=t.tensor_type)

    writer.write_header_to_file()
    writer.write_kv_data_to_file()
    writer.write_tensors_to_file()
    writer.close()

    check = gguf.GGUFReader(out_path)
    assert [t.name for t in check.tensors] == [t.name for t in src.tensors]
    assert check.fields[f"{ARCH}.decision.type"].contents() == "openjev"
    assert "systemone" in check.fields["tokenizer.chat_templates"].contents()
    for qtype in ("choice", "score", "noul"):
        assert check.fields[f"{ARCH}.decision.temperature.{qtype}"].contents() == TEMP
    print("ok", out_path, "tensors", len(check.tensors),
          "types", dict(Counter(t.tensor_type.name for t in check.tensors)))


if __name__ == "__main__":
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    main(*sys.argv[1:])
