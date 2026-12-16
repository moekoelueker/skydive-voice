// The Kokoro voice files, pinned to one Hugging Face commit with exact sizes and
// SHA-256 digests. Public facts about FluidInference/kokoro-82m-coreml, checked
// against a full download. 49 files, 94,759,376 bytes.

extension VoiceFiles {
    static let repository = "FluidInference/kokoro-82m-coreml"
    static let revision = "006395f65025af251858b1ab0a7178a6a1e73f9f"
    /// The seven-stage ANE chain, the af_heart voice and the vocabulary, under ANE/ in the repository.
    static let chain: [(String, Int64, String)] = [
        ("KokoroAlbert.mlmodelc/analytics/coremldata.bin", 243, "14a61873d8759a38b79c93f9021ae865f408f56301209a0168dbfc2283265ccd"),
        ("KokoroAlbert.mlmodelc/coremldata.bin", 433, "70b6d2f8429229f6800dda9480341669f7ac0eabf05a82934d8632ab2b4b63a6"),
        ("KokoroAlbert.mlmodelc/metadata.json", 2480, "fe1d005481f646707a948267ac089dfb2cd2ccea7d5827a14c28587eb4c89930"),
        ("KokoroAlbert.mlmodelc/model.mil", 101485, "2038154d06a20e399a8ae35ec5c9242702cb23db8dd24dde7679cd53708e4eae"),
        ("KokoroAlbert.mlmodelc/weights/weight.bin", 5718848, "36089a39359b800d3e2c60e5e8ac9217d8f2d1010a8b9273192290e621f1fabc"),
        ("KokoroAlignment.mlmodelc/analytics/coremldata.bin", 243, "f6074d1039a9151d0f97dc6ec9ee0cd9c7b865f1af646d718ab38b659fa84f3f"),
        ("KokoroAlignment.mlmodelc/coremldata.bin", 484, "9a0fb4a536f665a052914d7f17b0e6ac80a3614f702e4be87ac0302c1143a4ea"),
        ("KokoroAlignment.mlmodelc/metadata.json", 3021, "6f610d23b9f93c7f1a968d6a861efa99725a191de696bf1c3be334ead39b7f00"),
        ("KokoroAlignment.mlmodelc/model.mil", 8194, "eb3a618bda0cdf95cdffab586ef5c76333d0d0a1dcb881190b3ef414f3421b3e"),
        ("KokoroAlignment.mlmodelc/weights/weight.bin", 4128, "2e7d69128b59d615fc3d3cf85637a687235fc086b1eb136359adb11a61615f6b"),
        ("KokoroNoise_v2.mlmodelc/analytics/coremldata.bin", 243, "53af6bf61482f6002bdb6e3a62f30774cde6e96411aebd888222a34b369f3d04"),
        ("KokoroNoise_v2.mlmodelc/coremldata.bin", 440, "9911047f924b41f8b92811c32c50b7c718bd7b0c14842b3bc1b66b9ffe341a19"),
        ("KokoroNoise_v2.mlmodelc/metadata.json", 3020, "eb3102217532d952479c6f1b04d26d7ac4cdbc59875b6a23e8aae86e5e02c2bc"),
        ("KokoroNoise_v2.mlmodelc/model.mil", 93152, "60233949d896f15ef38aea19afda558935d7569fa77a3ca4babddd3ffe845a36"),
        ("KokoroNoise_v2.mlmodelc/weights/weight.bin", 4580160, "1102fc2d31dfcfe3de3978a4c78b65202ff8b0a4d55a9304213bd4e8bda66bc2"),
        ("KokoroPostAlbert.mlmodelc/analytics/coremldata.bin", 243, "6640044c875505382edbc361cdd56f3f1c30f082953e0f9473a31ae3f71e6c43"),
        ("KokoroPostAlbert.mlmodelc/coremldata.bin", 556, "86de3ab0c1e8c6f8842b57bc24695a5099590c49b864e3fa2737b1fb5b15ba3b"),
        ("KokoroPostAlbert.mlmodelc/metadata.json", 4171, "2e3be1af412a76e340120a01cd04a502666371ada86b1fdaf5a622896e0bf979"),
        ("KokoroPostAlbert.mlmodelc/model.mil", 60047, "450b73a3b179e1702e7b2210bad008eac20d58b2d6076e3c2de76290a66e5fef"),
        ("KokoroPostAlbert.mlmodelc/weights/weight.bin", 13806464, "e4f300a23cc2e05d38680d9fc94681cc722d445076d1d248f83255122ba091c8"),
        ("KokoroProsody.mlmodelc/analytics/coremldata.bin", 243, "7708aab83deabd72539512acd850447fa955187608d9710a828943aa8498c6b8"),
        ("KokoroProsody.mlmodelc/coremldata.bin", 421, "d65d87f246a6546c0fb7af6efe020106c38604e5c2b9ca00a78561c115dda33e"),
        ("KokoroProsody.mlmodelc/metadata.json", 2721, "a780887a790fe54e2ad14d26b2d936eca4fc6ab9f727e60f7e01f0c208163eef"),
        ("KokoroProsody.mlmodelc/model.mil", 79705, "e6b332f1ed1b22178a406a16c9767c0eed2d64b7f0c17c86ccb2b6abf863b1ed"),
        ("KokoroProsody.mlmodelc/weights/weight.bin", 8454272, "d3c2670eb0c528802f0815d917dcb77bf17faf063bd2bc09cfd0970e2bc1444c"),
        ("KokoroTail.mlmodelc/analytics/coremldata.bin", 243, "7dd3d6b8cfbcdcac37b46f6eb1312b842b972dc75f7cb9968f349fedfc0d77db"),
        ("KokoroTail.mlmodelc/coremldata.bin", 392, "f28f17e4217d7ec1bed48bff4c65287169daa9198315f6fffb00a1483831f5d3"),
        ("KokoroTail.mlmodelc/metadata.json", 1872, "7708ecc145eecf8e3ef5ef8979ea7a4f77d04c8da787454c6d9190e5300fc50b"),
        ("KokoroTail.mlmodelc/model.mil", 7014, "b0b8fd573bac76ba7eb85730eeb25538fc7f1c666ecbf939fd4b3a4ad4495ad7"),
        ("KokoroTail.mlmodelc/weights/weight.bin", 81088, "2d4877b5d2725a9f017653e391638bee1262d1877a080bce09726aae128fecb2"),
        ("KokoroVocoder.mlmodelc/analytics/coremldata.bin", 243, "1cc4f1e6436597c6d458a845570d9d0ace458813ff90f225d08e0e713496b463"),
        ("KokoroVocoder.mlmodelc/coremldata.bin", 626, "71bac80d2f2f077fefc0d66cdc39c0faaa96540b3a6149093ef29de01b1f8764"),
        ("KokoroVocoder.mlmodelc/metadata.json", 4331, "a8e768f151225a52476d35f6ab90805ae00f1f78b83be4ca21327029c800c183"),
        ("KokoroVocoder.mlmodelc/model.mil", 309000, "52f2febec45094e78a5948a3a47f023be8fc57cfd48cc99e8d4c358a13674ef2"),
        ("KokoroVocoder.mlmodelc/weights/weight.bin", 48889920, "6d1f96eb50218ab687b12d6d862d2ae854c12b7165c3cd9b6b5cef261ef02ff1"),
        ("af_heart.bin", 522240, "d583ccff3cdca2f7fae535cb998ac07e9fcb90f09737b9a41fa2734ec44a8f0b"),
        ("vocab.json", 1416, "8d65b0188b77eafc60751dac42bbac7ab5f5685074af44db91d1877b42dc1d7c"),
    ]
    /// FluidAudio's shared English G2P model and Misaki lexicon, at the repository root.
    static let shared: [(String, Int64, String)] = [
        ("G2PDecoder.mlmodelc/analytics/coremldata.bin", 243, "dbf1767747fdc188222d467a45b04608b396c76c71db3abb18a5fb3680ef9827"),
        ("G2PDecoder.mlmodelc/coremldata.bin", 545, "607e960f19b4d9a30317a5a11869fcce84b300a909fcab2cc756c0d98e2dacd9"),
        ("G2PDecoder.mlmodelc/metadata.json", 3064, "e54e98484fd60d26f22fd3c4e7fe87b0d92a5d2de1f958cc3c4bb36d4ae06a44"),
        ("G2PDecoder.mlmodelc/model.mil", 19737, "fe647c598e0d9454d360b8ee49a59ae57ca147fc5330863ba84ccb90dce482ad"),
        ("G2PDecoder.mlmodelc/weights/weight.bin", 828030, "cbaeb4e743359f607ab161af0c6d8a817462fdaec622ee788ef8ef952c5f8214"),
        ("G2PEncoder.mlmodelc/analytics/coremldata.bin", 243, "cf7fbd7e7a65529b2d2bf3941e458a0ab6dff7a298bf48e205a1727c81c26a99"),
        ("G2PEncoder.mlmodelc/coremldata.bin", 398, "0f14d46ca9fd06c68b4717294575b2b99449e67d40b7a2c56f926bf05cd90b11"),
        ("G2PEncoder.mlmodelc/metadata.json", 2034, "c8e0cfd7f494ac1b3662ff8f1914b2b45f79ffb2791724cdc0576981996732e1"),
        ("G2PEncoder.mlmodelc/model.mil", 20392, "8c617e569f37286b056dad800d862dc145be9a95fa9ed43857bb646ba199d7da"),
        ("G2PEncoder.mlmodelc/weights/weight.bin", 694592, "6926bcd2827d21fec82839487b987e06f85fd8a6a5bb896bc4f6062461d014ec"),
        ("g2p_vocab.json", 1665, "295ed64b86c2820cd665b0602ae50c6947c0e82ac643082873e0be87dca282ce"),
        ("us_lexicon_cache.json", 10444631, "6b36ba313202227d6914ad32cd684a0304bd2757e9ec4158ea7bc36ec40e224e"),
    ]
}
