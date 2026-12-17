# pyright: reportMissingImports=false, reportOptionalMemberAccess=false, reportOptionalCall=false, reportAttributeAccessIssue=false
"""Local-only EmbeddingGemma 2 inference and Whisper transcription over a private stdin/stdout pipe."""
import argparse
import base64
import contextlib
import glob
import importlib.util
import json
import math
import os
from pathlib import Path
import sys
import traceback
import types
from typing import Any
import wave

for key in ("HF_HUB_OFFLINE", "TRANSFORMERS_OFFLINE", "HF_HUB_DISABLE_TELEMETRY", "DO_NOT_TRACK"):
    os.environ[key] = "1"
os.environ["TOKENIZERS_PARALLELISM"] = "false"
os.environ["PYTHONDONTWRITEBYTECODE"] = "1"

_SUPPORTED_SOFT_TOKENS = (70, 140, 280, 560, 1120)
# Conservative -80 dBFS RMS gate skips pure digital silence without dropping quiet speech.
_SILENCE_RMS_THRESHOLD = float(os.environ.get("CARFO_SILENCE_RMS", "1e-4"))


def read_pcm16_wav(path, max_seconds, offset_seconds=0.0, duration_seconds=None):
    import numpy as np
    with wave.open(str(Path(path).resolve(strict=True)), "rb") as audio:
        if audio.getnchannels() != 1 or audio.getframerate() != 16000 or audio.getsampwidth() != 2:
            raise ValueError("Audio lokal harus berupa WAV mono 16 kHz PCM16.")
        framerate = audio.getframerate()
        total_frames = audio.getnframes()
        start_frame = int(offset_seconds * framerate)
        if start_frame >= total_frames:
            return np.zeros(0, dtype=np.float32)
        audio.setpos(start_frame)
        frames_to_read = total_frames - start_frame
        if duration_seconds is not None:
            frames_to_read = min(frames_to_read, int(duration_seconds * framerate))
        frames_to_read = min(frames_to_read, int(framerate * max_seconds))
        return np.frombuffer(audio.readframes(frames_to_read), dtype="<i2").astype(np.float32) / 32768.0


def _get_aspect_ratio_preserving_size(height: int, width: int, patch_size: int, max_patches: int, pooling_kernel_size: int):
    target_px = max_patches * (patch_size ** 2)
    factor = math.sqrt(target_px / (height * width))
    side_mult = pooling_kernel_size * patch_size
    target_height = int(math.floor(factor * height / side_mult)) * side_mult
    target_width = int(math.floor(factor * width / side_mult)) * side_mult
    if target_height == 0 and target_width == 0:
        raise ValueError("Attempting to resize to a 0 x 0 image.")
    max_side_length = (max_patches // (pooling_kernel_size ** 2)) * side_mult
    if target_height == 0:
        target_height = side_mult
        target_width = min(int(math.floor(width / height)) * side_mult, max_side_length)
    elif target_width == 0:
        target_width = side_mult
        target_height = min(int(math.floor(height / width)) * side_mult, max_side_length)
    return target_height, target_width


class _FastImageProcessor:
    """Zero-transformers NumPy/Pillow port of EmbeddingGemma2ImageProcessor."""

    def __init__(self, cfg: dict[str, Any]):
        self.patch_size = int(cfg.get("patch_size", 16))
        self.max_soft_tokens = int(cfg.get("max_soft_tokens", 280))
        self.pooling_kernel_size = int(cfg.get("pooling_kernel_size", 3))
        self.do_resize = bool(cfg.get("do_resize", True))
        self.resample = int(cfg.get("resample", 3))  # 3 = PIL.Image.BICUBIC
        self.do_rescale = bool(cfg.get("do_rescale", True))
        self.rescale_factor = float(cfg.get("rescale_factor", 1.0 / 255.0))
        self.do_normalize = bool(cfg.get("do_normalize", False))
        self.image_mean = cfg.get("image_mean", [0.0, 0.0, 0.0])
        self.image_std = cfg.get("image_std", [1.0, 1.0, 1.0])

    def __call__(self, images, return_tensors="np", max_soft_tokens=None):
        import numpy as np
        from PIL import Image

        budget = int(max_soft_tokens) if max_soft_tokens is not None else self.max_soft_tokens
        if budget not in _SUPPORTED_SOFT_TOKENS:
            budget = self.max_soft_tokens
        pool_sq = self.pooling_kernel_size ** 2
        max_patches = budget * pool_sq
        ps = self.patch_size
        mean = np.asarray(self.image_mean, dtype=np.float32).reshape(-1, 1, 1) if self.do_normalize else None
        std = np.asarray(self.image_std, dtype=np.float32).reshape(-1, 1, 1) if self.do_normalize else None

        pixels_list, positions_list, counts = [], [], []
        for img in images:
            if img.mode != "RGB":
                img = img.convert("RGB")
            width, height = img.size
            if self.do_resize:
                target_h, target_w = _get_aspect_ratio_preserving_size(height, width, ps, max_patches, self.pooling_kernel_size)
                if (target_h, target_w) != (height, width):
                    img = img.resize((target_w, target_h), self.resample)
                    width, height = target_w, target_h

            arr = np.asarray(img, dtype=np.float32)  # (H, W, 3)
            if self.do_rescale:
                arr *= self.rescale_factor
            arr = arr.transpose(2, 0, 1)  # (3, H, W)
            if self.do_normalize:
                arr = (arr - mean) / std

            ph = height // ps
            pw = width // ps
            patches = arr.reshape(3, ph, ps, pw, ps).transpose(1, 3, 2, 4, 0).reshape(ph * pw, ps * ps * 3)
            grid_x, grid_y = np.meshgrid(np.arange(pw, dtype=np.int64), np.arange(ph, dtype=np.int64), indexing="xy")
            positions = np.stack((grid_x, grid_y), axis=-1).reshape(-1, 2)

            num_patches = patches.shape[0]
            counts.append(num_patches // pool_sq)
            target_len = max(max_patches, num_patches)
            if num_patches < target_len:
                pad_n = target_len - num_patches
                patches = np.pad(patches, ((0, pad_n), (0, 0)), mode="constant", constant_values=0)
                positions = np.pad(positions, ((0, pad_n), (0, 0)), mode="constant", constant_values=-1)
            pixels_list.append(patches)
            positions_list.append(positions)

        return {
            "pixel_values": np.stack(pixels_list),
            "image_position_ids": np.stack(positions_list),
            "num_soft_tokens_per_image": counts,
        }


class _FastTokenizerWrapper:
    """Rust HuggingFace `tokenizers` wrapper (loads in ~15 ms without importing transformers/torch)."""

    def __init__(self, directory: Path, pad_token_id: int):
        import tokenizers  # type: ignore

        tok_file = directory / "tokenizer.json"
        if not tok_file.exists():
            raise FileNotFoundError("tokenizer.json not found")
        self._tok = tokenizers.Tokenizer.from_file(str(tok_file))
        self.pad_token_id = pad_token_id
        self._tok.no_padding()
        self._tok.no_truncation()

    def id_to_token(self, token_id: int | None) -> str | None:
        if token_id is None:
            return None
        return self._tok.id_to_token(int(token_id))

    def __call__(self, texts: list[str], padding: bool = True, truncation: bool = False, max_length: int | None = None, return_tensors: str = "np"):
        import numpy as np

        if truncation and max_length is not None:
            self._tok.enable_truncation(max_length=int(max_length))
        else:
            self._tok.no_truncation()

        encodings = self._tok.encode_batch(texts)
        if not encodings:
            return {"input_ids": np.zeros((0, 0), dtype=np.int32), "attention_mask": np.zeros((0, 0), dtype=np.int32)}

        max_len = max(len(enc.ids) for enc in encodings)
        batch_size = len(encodings)
        input_ids = np.full((batch_size, max_len), self.pad_token_id, dtype=np.int32)
        attention_mask = np.zeros((batch_size, max_len), dtype=np.int32)
        for i, enc in enumerate(encodings):
            ids = enc.ids
            n = len(ids)
            if n > 0:
                input_ids[i, :n] = ids
                attention_mask[i, :n] = 1
        return {"input_ids": input_ids, "attention_mask": attention_mask}


class _FastProcessor:
    """Zero-torch, zero-transformers processor matching EmbeddingGemma2Processor."""

    def __init__(self, directory: Path, config: dict[str, Any], feature_extractor: Any):
        proc_cfg: dict[str, Any] = {}
        for fname in ("processor_config.json", "preprocessor_config.json"):
            p = directory / fname
            if p.exists():
                try:
                    proc_cfg.update(json.loads(p.read_text()))
                except Exception:
                    pass
        tok_cfg: dict[str, Any] = {}
        tok_cfg_path = directory / "tokenizer_config.json"
        if tok_cfg_path.exists():
            try:
                tok_cfg = json.loads(tok_cfg_path.read_text())
            except Exception:
                pass

        text_cfg = config.get("text_config", {})
        pad_id = int(text_cfg.get("pad_token_id", 0))
        self.tokenizer = _FastTokenizerWrapper(directory, pad_token_id=pad_id)
        self.image_processor = _FastImageProcessor(proc_cfg.get("image_processor", proc_cfg))
        self.feature_extractor = feature_extractor

        def _tok_str(key: str, id_key: str, default: str) -> str:
            val = tok_cfg.get(key)
            if isinstance(val, dict):
                val = val.get("content")
            if isinstance(val, str) and val:
                return val
            tid = config.get(id_key)
            if tid is not None:
                found = self.tokenizer.id_to_token(int(tid))
                if found:
                    return found
            return default

        self.boi_token = _tok_str("boi_token", "boi_token_id", "<|image|>")
        self.eoi_token = _tok_str("eoi_token", "eoi_token_id", "<|/image|>")
        self.image_token = _tok_str("image_token", "image_token_id", "<|image_soft_token|>")
        self.boa_token = _tok_str("boa_token", "boa_token_id", "<|audio|>")
        self.eoa_token = _tok_str("eoa_token", "eoa_token_id", "<|/audio|>")
        self.audio_token = _tok_str("audio_token", "audio_token_id", "<|audio_soft_token|>")

    def replace_image_token(self, image_inputs: dict, image_idx: int) -> str:
        num_soft_tokens = image_inputs["num_soft_tokens_per_image"][image_idx]
        return f"{self.boi_token}{self.image_token * num_soft_tokens}{self.eoi_token}"

    def replace_audio_token(self, audio_inputs: dict, audio_idx: int) -> str:
        mask = audio_inputs["input_features_mask"][audio_idx]
        t = len(mask)
        for _ in range(2):
            t_out = (t + 2 - 3) // 2 + 1
            mask = mask[::2][:t_out]
            t = len(mask)
        return f"{self.boa_token}{self.audio_token * int(mask.sum())}{self.eoa_token}"


def _load_embedding_gemma2_fast(directory: Path, config: dict[str, Any]):
    """
    Loads EmbeddingGemma 2 directly with mlx.core + mlx.nn + Rust tokenizers,
    bypassing mlx_vlm.__init__ / transformers / torch / scipy (~130 ms vs ~3,670 ms).
    """
    import mlx.core as mx  # type: ignore
    import mlx.nn as nn  # type: ignore

    spec = importlib.util.find_spec("mlx_vlm")
    if spec is None or spec.origin is None:
        raise ImportError("mlx_vlm package not found")
    vlm_root = Path(spec.origin).parent

    # Only install lightweight namespace stubs when mlx_vlm has not already been imported
    if "mlx_vlm" not in sys.modules:
        def _stub_pkg(name: str, path: Path):
            mod = types.ModuleType(name)
            mod.__path__ = [str(path)]
            mod.__package__ = name
            sys.modules[name] = mod

        _stub_pkg("mlx_vlm", vlm_root)
        _stub_pkg("mlx_vlm.models", vlm_root / "models")
        _stub_pkg("mlx_vlm.models.gemma4", vlm_root / "models" / "gemma4")
        _stub_pkg("mlx_vlm.models.embedding_gemma2", vlm_root / "models" / "embedding_gemma2")

        class RMSNormNoScale(nn.Module):
            def __init__(self, dim: int, eps: float = 1e-6):
                super().__init__()
                self.eps = eps
            def __call__(self, x: mx.array) -> mx.array:
                return mx.fast.rms_norm(x, None, self.eps)

        class MultimodalEmbedder(nn.Module):
            def __init__(self, embedding_dim: int, text_hidden_size: int, eps: float = 1e-6):
                super().__init__()
                self.embedding_projection = nn.Linear(embedding_dim, text_hidden_size, bias=False)
                self.embedding_pre_projection_norm = RMSNormNoScale(embedding_dim, eps=eps)
            def __call__(self, inputs_embeds: mx.array) -> mx.array:
                return self.embedding_projection(self.embedding_pre_projection_norm(inputs_embeds))

        lang_mod = types.ModuleType("mlx_vlm.models.gemma4.language")
        lang_mod.RMSNormNoScale = RMSNormNoScale
        sys.modules["mlx_vlm.models.gemma4.language"] = lang_mod

        g4_mod = types.ModuleType("mlx_vlm.models.gemma4.gemma4")
        g4_mod.MultimodalEmbedder = MultimodalEmbedder
        sys.modules["mlx_vlm.models.gemma4.gemma4"] = g4_mod

    from mlx_vlm.models.embedding_gemma2.config import ModelConfig  # type: ignore
    from mlx_vlm.models.embedding_gemma2.embedding_gemma2 import Model  # type: ignore
    from mlx_vlm.models.gemma4.audio_feature_extractor import Gemma4AudioFeatureExtractor  # type: ignore

    # Collect safetensors files
    index_file = directory / "model.safetensors.index.json"
    weight_files: list[str] = []
    if index_file.exists():
        try:
            weight_map = json.loads(index_file.read_text()).get("weight_map", {})
            weight_files = [str(directory / shard) for shard in sorted(set(weight_map.values())) if (directory / shard).exists()]
        except Exception:
            weight_files = []
    if not weight_files:
        weight_files = sorted(wf for wf in glob.glob(str(directory / "*.safetensors")) if not wf.endswith("consolidated.safetensors"))
    if not weight_files:
        raise FileNotFoundError(f"No safetensors found in {directory}")

    # Load audio feature extractor config from processor_config.json if present
    audio_cfg: dict[str, Any] = {}
    proc_path = directory / "processor_config.json"
    if proc_path.exists():
        try:
            audio_cfg = dict(json.loads(proc_path.read_text()).get("feature_extractor", {}))
            sr = audio_cfg.get("sampling_rate", 16000)
            for name in ("frame_length", "hop_length"):
                if name in audio_cfg:
                    audio_cfg[name + "_ms"] = audio_cfg.pop(name) * 1000.0 / sr
        except Exception:
            audio_cfg = {}
    # Filter to accepted kwargs of Gemma4AudioFeatureExtractor
    import inspect
    valid_audio_params = set(inspect.signature(Gemma4AudioFeatureExtractor.__init__).parameters) - {"self"}
    audio_cfg = {k: v for k, v in audio_cfg.items() if k in valid_audio_params}
    # Force Gemma4AudioFeatureExtractor to use its built-in pure-NumPy _mel_filter_bank instead of importing transformers/torch
    prev_tf_audio = sys.modules.get("transformers.audio_utils", ...)
    sys.modules["transformers.audio_utils"] = None  # type: ignore[assignment]
    try:
        feature_extractor = Gemma4AudioFeatureExtractor(**audio_cfg)
    finally:
        if prev_tf_audio is ...:
            sys.modules.pop("transformers.audio_utils", None)
        else:
            sys.modules["transformers.audio_utils"] = prev_tf_audio

    processor = _FastProcessor(directory, config, feature_extractor)

    model_config = ModelConfig.from_dict(config)
    model = Model(model_config)

    weights: dict[str, Any] = {}
    for wf in weight_files:
        weights.update(mx.load(wf))
    weights = model.sanitize(weights)

    quantization = config.get("quantization") or config.get("quantization_config")
    if isinstance(quantization, dict) and "bits" in quantization:
        bits = int(quantization.get("bits", 4))
        group_size = int(quantization.get("group_size", 64))
        mode = str(quantization.get("mode", "affine"))
        nn.quantize(
            model,
            group_size=group_size,
            bits=bits,
            mode=mode,
            class_predicate=lambda p, m: hasattr(m, "to_quantized") and f"{p}.scales" in weights,
        )

    model.load_weights(list(weights.items()), strict=False)

    # Optional opt-in runtime weight quantization for faster memory-bandwidth-bound queries
    runtime_q = os.environ.get("CARFO_QUANTIZE_BITS", "").strip()
    if runtime_q in ("4", "8") and quantization is None:
        nn.quantize(model, bits=int(runtime_q), group_size=64)

    model.eval()
    mx.eval(model.parameters())
    return model, processor, mx


class Transcriber:
    """Whisper speech-to-text with sentence-level timestamps, fully offline."""

    def __init__(self, directory):
        self.directory = Path(directory).resolve() if directory else None

    def release(self):
        if "mlx_whisper.transcribe" in sys.modules:
            try:
                holder = getattr(sys.modules["mlx_whisper.transcribe"], "ModelHolder", None)
                if holder is not None:
                    holder.model = None
                    holder.model_path = None
            except Exception:
                pass

    def transcribe(self, request: dict[str, Any]) -> dict[str, Any]:
        if self.directory is None or not (self.directory / "config.json").exists():
            raise RuntimeError("Model transkripsi Whisper belum ditemukan. Siapkan mlx-community/whisper-small-mlx di Mac ini.")
        offset = float(request.get("offset", 0.0))
        duration = request.get("duration")
        duration_sec = float(duration) if duration is not None else None
        samples = read_pcm16_wav(request["path"], max_seconds=4 * 3600, offset_seconds=offset, duration_seconds=duration_sec)
        if len(samples) == 0:
            return {"cues": [], "language": None}

        # Fast RMS silence gate (<0.2 ms): skip pure digital silence before even importing/running Whisper
        import numpy as np
        rms = float(np.sqrt(np.mean(samples * samples)))
        if rms < _SILENCE_RMS_THRESHOLD:
            del samples
            return {"cues": [], "language": None}

        try:
            import mlx_whisper  # type: ignore
        except ImportError as error:
            raise RuntimeError("Paket mlx-whisper belum terpasang di runtime Python. " + str(error)) from error
        language = request.get("language") or None
        result = mlx_whisper.transcribe(
            samples,
            path_or_hf_repo=str(self.directory),
            language=language,
            condition_on_previous_text=False,
            verbose=None,
        )
        cues = []
        for segment in result.get("segments", []):
            text = str(segment.get("text", "")).strip()
            start, end = float(segment.get("start", 0)), float(segment.get("end", 0))
            if not text or end <= start:
                continue
            if float(segment.get("no_speech_prob", 0)) > 0.6 and float(segment.get("avg_logprob", 0)) < -1.0:
                continue
            cues.append({"start": start + offset, "end": end + offset, "text": text})
        language_result = result.get("language")
        del samples, result
        return {"cues": cues, "language": language_result}


class EmbeddingEngine:
    _SUPPORTED_KEYS = {
        "input_ids",
        "attention_mask",
        "pixel_values",
        "image_position_ids",
        "pixel_values_videos",
        "video_position_ids",
        "input_features",
        "input_features_mask",
        "position_ids",
    }

    def __init__(self, directory):
        self.directory = Path(directory).resolve(strict=True)
        self.config = json.loads((self.directory / "config.json").read_text())
        if self.config.get("model_type") != "embedding_gemma2":
            raise ValueError("Pilih folder model EmbeddingGemma 2 yang berisi config.json dan bobot safetensors.")
        self.model: Any = None
        self.processor: Any = None
        self.mx: Any = None
        self.op_count = 0

    def load(self):
        if self.model is not None:
            return
        try:
            self.model, self.processor, self.mx = _load_embedding_gemma2_fast(self.directory, self.config)
            if hasattr(self.mx, "set_cache_limit"):
                self.mx.set_cache_limit(512 * 1024 * 1024)
            print("EmbeddingGemma 2 loaded locally using fast MLX loader.", file=sys.stderr, flush=True)
            return
        except Exception as fast_err:
            print(f"Fast MLX loader fallback ({fast_err}); using mlx_vlm.utils.load.", file=sys.stderr, flush=True)

        # Clean up any partial stubs if fast loader failed before full import
        for mod_name in list(sys.modules):
            if mod_name == "mlx_vlm" or mod_name.startswith("mlx_vlm."):
                del sys.modules[mod_name]

        try:
            import mlx.core as mx  # type: ignore
            from mlx_vlm.utils import load  # type: ignore
            self.model, self.processor = load(str(self.directory), local_files_only=True, trust_remote_code=False)
            self.mx = mx
            if hasattr(self.mx, "set_cache_limit"):
                self.mx.set_cache_limit(512 * 1024 * 1024)
            print("EmbeddingGemma 2 loaded locally using MLX.", file=sys.stderr, flush=True)
        except ImportError as error:
            raise RuntimeError("Mesin MLX belum dapat dimuat. Pastikan runtime Python mendukung mlx dan mlx_vlm untuk EmbeddingGemma 2. " + str(error)) from error

    def clear_cache(self):
        if self.mx is not None:
            try:
                if hasattr(self.mx, "clear_cache"):
                    self.mx.clear_cache()
                elif hasattr(self.mx, "metal") and hasattr(self.mx.metal, "clear_cache"):
                    self.mx.metal.clear_cache()
            except Exception:
                pass
        import gc
        gc.collect()

    def _run_model(self, raw_inputs: dict[str, Any]):
        import numpy as np

        inputs = {
            key: value if isinstance(value, self.mx.array) else self.mx.array(value)
            for key, value in raw_inputs.items()
            if key in self._SUPPORTED_KEYS
        }
        result = self.model(**inputs).text_embeds
        self.mx.eval(result)
        arr = np.asarray(result.astype(self.mx.float32), dtype=np.float32)
        del inputs, result
        if arr.ndim == 1:
            arr = arr[None, :]
        if arr.shape[-1] != 768 or not np.all(np.isfinite(arr)):
            raise ValueError("Model menghasilkan embedding tidak valid.")
        norms = np.linalg.norm(arr, axis=-1, keepdims=True)
        if np.any(norms <= 0):
            raise ValueError("Model menghasilkan embedding kosong.")
        # Normalize on CPU only if model output drifted from unit norm
        if np.any(np.abs(norms - 1.0) > 1e-4):
            arr = arr / norms
        return np.ascontiguousarray(arr, dtype="<f4")

    @staticmethod
    def _encode_single(vec, prefer_json: bool) -> dict[str, Any]:
        if prefer_json:
            return {"embedding": vec.tolist(), "dimensions": 768}
        return {"embedding_f32": base64.b64encode(vec.tobytes()).decode("ascii"), "dimensions": 768}

    @staticmethod
    def _encode_batch(arr, prefer_json: bool) -> dict[str, Any]:
        if prefer_json:
            return {"embeddings": arr.tolist(), "dimensions": 768}
        return {
            "embeddings_f32": base64.b64encode(arr.tobytes()).decode("ascii"),
            "count": int(arr.shape[0]),
            "dimensions": 768,
        }

    def _extract_audio_batch(self, waveforms: list[Any]) -> dict[str, Any]:
        import numpy as np

        media = self.processor.feature_extractor(waveforms, sampling_rate=16000, return_tensors="np", padding=True)
        feats = media["input_features"]
        masks = media["input_features_mask"]
        if isinstance(feats, list):
            max_t = max(int(f.shape[0]) for f in feats)
            feat_dim = int(feats[0].shape[-1])
            padded_f = np.zeros((len(feats), max_t, feat_dim), dtype=np.float32)
            padded_m = np.zeros((len(feats), max_t), dtype=np.bool_)
            for i, (f, m) in enumerate(zip(feats, masks)):
                t = int(f.shape[0])
                padded_f[i, :t] = np.asarray(f, dtype=np.float32)
                padded_m[i, :t] = np.asarray(m, dtype=np.bool_)
            media = {"input_features": padded_f, "input_features_mask": padded_m}
        return media

    def encode(self, request: dict[str, Any]) -> dict[str, Any]:
        self.load()
        op = request["op"]
        prefer_json = request.get("format") == "json"

        if op == "verify":
            return {"backend": "MLX · Apple Silicon", "model": "EmbeddingGemma 2", "dimensions": 768}
        if op == "purge":
            self.clear_cache()
            self.op_count = 0
            return {"purged": True}

        if op == "texts":
            texts = request.get("texts", [])
            if not 1 <= len(texts) <= 64:
                raise ValueError("Satu permintaan harus berisi 1 hingga 64 teks.")
            try:
                encoded = self.processor.tokenizer(texts, padding=True, truncation=True, max_length=2048, return_tensors="np")
                arr = self._run_model(encoded)
                return self._encode_batch(arr, prefer_json)
            except Exception:
                import numpy as np
                rows = [self._run_model(self.processor.tokenizer([t], padding=True, truncation=True, max_length=2048, return_tensors="np"))[0] for t in texts]
                arr = np.ascontiguousarray(np.stack(rows), dtype="<f4")
                return self._encode_batch(arr, prefer_json)

        if op == "images_batch":
            from PIL import Image
            items = request.get("items", [])
            if not 1 <= len(items) <= 16:
                raise ValueError("Batch gambar harus berisi 1 hingga 16 item.")
            max_soft_tokens = request.get("max_soft_tokens")
            frames = []
            counts_per_item: list[int] = []
            for paths in items:
                if not 1 <= len(paths) <= 8:
                    raise ValueError("Satu segmen harus berisi 1 hingga 8 frame.")
                counts_per_item.append(len(paths))
                for path in paths:
                    with Image.open(Path(path).resolve(strict=True)) as image:
                        frames.append(image.convert("RGB").copy())
            img_kwargs: dict[str, Any] = {"return_tensors": "np"}
            if max_soft_tokens is not None:
                img_kwargs["max_soft_tokens"] = int(max_soft_tokens)
            media = self.processor.image_processor(images=frames, **img_kwargs)
            del frames
            prompts = []
            offset = 0
            for n in counts_per_item:
                prompts.append("".join(self.processor.replace_image_token(media, offset + i) for i in range(n)))
                offset += n
            text = self.processor.tokenizer(prompts, return_tensors="np", padding=True)
            arr = self._run_model({**media, **text})
            return self._encode_batch(arr, prefer_json)

        if op == "audio_batch":
            path = request["path"]
            segments = request.get("segments", [])
            if not 1 <= len(segments) <= 16:
                raise ValueError("Batch audio harus berisi 1 hingga 16 segmen.")
            waveforms = []
            for seg in segments:
                offset = float(seg.get("offset", 0.0))
                duration = seg.get("duration")
                duration_sec = float(duration) if duration is not None else 30.0
                waveforms.append(read_pcm16_wav(path, max_seconds=30, offset_seconds=offset, duration_seconds=duration_sec))
            media = self._extract_audio_batch(waveforms)
            del waveforms
            prompts = [self.processor.replace_audio_token(media, i) for i in range(len(segments))]
            text = self.processor.tokenizer(prompts, return_tensors="np", padding=True)
            arr = self._run_model({**media, **text})
            return self._encode_batch(arr, prefer_json)

        if op == "text":
            text = request.get("text", "").strip()
            if not text or len(text) > 12000:
                raise ValueError("Tulis pencarian yang lebih singkat.")
            inputs = self.processor.tokenizer([text], padding=True, truncation=True, max_length=2048, return_tensors="np")
        elif op == "images":
            from PIL import Image
            paths = request.get("paths", [])
            if not 1 <= len(paths) <= 8:
                raise ValueError("Satu segmen harus berisi 1 hingga 8 frame.")
            max_soft_tokens = request.get("max_soft_tokens")
            frames = []
            for path in paths:
                with Image.open(Path(path).resolve(strict=True)) as image:
                    frames.append(image.convert("RGB").copy())
            img_kwargs = {"return_tensors": "np"}
            if max_soft_tokens is not None:
                img_kwargs["max_soft_tokens"] = int(max_soft_tokens)
            media = self.processor.image_processor(images=frames, **img_kwargs)
            prompt = "".join(self.processor.replace_image_token(media, index) for index in range(len(frames)))
            text = self.processor.tokenizer([prompt], return_tensors="np", padding=True)
            inputs = {**media, **text}
            del frames
        elif op == "audio":
            offset = float(request.get("offset", 0.0))
            duration = request.get("duration")
            duration_sec = float(duration) if duration is not None else 30.0
            samples = read_pcm16_wav(request["path"], max_seconds=30, offset_seconds=offset, duration_seconds=duration_sec)
            media = self._extract_audio_batch([samples])
            prompt = self.processor.replace_audio_token(media, 0)
            text = self.processor.tokenizer([prompt], return_tensors="np", padding=True)
            inputs = {**media, **text}
            del samples
        else:
            raise ValueError("Operasi mesin lokal tidak dikenali.")

        arr = self._run_model(inputs)
        return self._encode_single(arr[0], prefer_json)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", required=True)
    parser.add_argument("--whisper", default=None)
    args = parser.parse_args()
    with contextlib.redirect_stdout(sys.stderr):
        engine = EmbeddingEngine(args.model)
        transcriber = Transcriber(args.whisper)
    for line in sys.stdin:
        req_id = None
        try:
            request = json.loads(line)
            req_id = request.get("id")
            response: dict[str, Any]
            with contextlib.redirect_stdout(sys.stderr):
                op = request.get("op")
                if op == "transcribe":
                    response = transcriber.transcribe(request)
                elif op == "purge":
                    transcriber.release()
                    engine.clear_cache()
                    engine.op_count = 0
                    response = {"ok": True, "purged": True}
                else:
                    response = engine.encode(request)
            response["ok"] = True
        except Exception as error:
            traceback.print_exc(file=sys.stderr)
            response = {"ok": False, "error": str(error)}
        if req_id is not None:
            response["id"] = req_id
        print(json.dumps(response, ensure_ascii=False, allow_nan=False), flush=True)


if __name__ == "__main__":
    main()
