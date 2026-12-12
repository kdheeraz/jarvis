# Adds the metadata sherpa-onnx needs to a Piper .onnx and writes tokens.txt.
# usage: convert_piper.py <in.onnx> <in.onnx.json> <out_dir> <out_name>
import json, sys, onnx
src, cfgp, out_dir, name = sys.argv[1:5]
cfg = json.load(open(cfgp))
with open(f"{out_dir}/tokens.txt", "w", encoding="utf-8") as f:
    for sym, ids in cfg["phoneme_id_map"].items():
        f.write(f"{sym} {ids[0]}\n")
m = onnx.load(src)
meta = {
    "model_type": "vits", "comment": "piper", "language": "English",
    "voice": cfg["espeak"]["voice"], "has_espeak": 1,
    "n_speakers": cfg.get("num_speakers", 1),
    "sample_rate": cfg["audio"]["sample_rate"],
}
del m.metadata_props[:]
for k, v in meta.items():
    p = m.metadata_props.add(); p.key = k; p.value = str(v)
onnx.save(m, f"{out_dir}/{name}")
print(meta)
