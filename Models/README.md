# 可选的本机说话人标记

基础构建不含声纹或模型。需要在 Mac 为转写片段自动标记说话人时，先在仓库根目录执行以下命令。

```sh
python3 -B Scripts/voice-models.py --fetch
bash Scripts/build.sh --voice-models
```

第一条命令从 [Fluid Inference 的固定版本](https://huggingface.co/FluidInference/speaker-diarization-coreml/tree/7eab74f3463c736418d0eb10296261ae581146c9) 下载 `Segmentation`、`FBank`、`Embedding` 三个 Core ML 模型及来源和许可文件，在临时目录逐项核对 [SHA-256 清单](voice-sha256.json)。校验通过后才放入本地 `Models/VoiceModels`。第二条命令用 `project.models.yml` 将其加入 Mac 应用。仅核对已有文件可以运行 `python3 -B Scripts/voice-models.py`。

这些模型由 Fluid Inference 转换自 [pyannote Community-1](https://huggingface.co/pyannote/speaker-diarization-community-1)，包含基于 WeSpeaker ResNet34 的声学特征模型。脚本按原样下载，三份模型适用 [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)。请保留上游 `LICENSE`、`NOTICE.md`、`PROVENANCE.md` 和 `provenance.json`。模型文件不纳入本仓库的 MIT 许可。

如需登记自己的声音，在 Mac 选择仅含本人声音的片段。个人声音特征保存在本机钥匙串。说话人标记可能有误，请按需回听并校正。
