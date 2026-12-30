// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Core",
    platforms: [
        .macOS("27.0")
    ],
    products: [
        .library(name: "MoonlightCore", targets: ["MoonlightCore"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.0.0")
    ],
    targets: [
        // libopus, compiled from the pristine upstream checkout at the repository
        // root (reached through the `vendor` symlink), a floating-point build with
        // the ARM NEON intrinsics compiled in. Serval is Apple-silicon-only and
        // every arm64 chip has NEON, so the OPUS_ARM_PRESUME_* defines route calls
        // straight to the NEON paths at compile time, with no run-time CPU
        // detection. Surround audio arrives as several coupled Opus streams and
        // needs opus_multistream_decode, which Core Audio's own decoder cannot do;
        // this target is the codec underneath MultistreamOpusDecoder. The source
        // list is upstream's own manifests (opus_sources.mk + celt_sources.mk +
        // silk_sources.mk, common plus the FLOAT and ARM_NEON_INTR variants), so
        // nothing here is edited: the run-time-detection (RTCD), assembly, NE10,
        // and fixed-point groups are simply left off the list. VAR_ARRAYS picks the
        // thread-safe C99 stack-allocation path; the deep-PLC/DRED/OSCE neural
        // extras stay off because their ENABLE_* defines are absent.
        .target(
            name: "COpus",
            path: "Sources/COpus",
            sources: [
            // Serval's own file: non-variadic wrappers around opus_encoder_ctl,
            // which Swift cannot call. Everything else below is upstream.
            "shim.c",
            "vendor/src/opus.c",
            "vendor/src/opus_decoder.c",
            "vendor/src/opus_encoder.c",
            "vendor/src/extensions.c",
            "vendor/src/opus_multistream.c",
            "vendor/src/opus_multistream_encoder.c",
            "vendor/src/opus_multistream_decoder.c",
            "vendor/src/repacketizer.c",
            "vendor/src/opus_projection_encoder.c",
            "vendor/src/opus_projection_decoder.c",
            "vendor/src/mapping_matrix.c",
            "vendor/src/analysis.c",
            "vendor/src/mlp.c",
            "vendor/src/mlp_data.c",
            "vendor/celt/bands.c",
            "vendor/celt/celt.c",
            "vendor/celt/celt_encoder.c",
            "vendor/celt/celt_decoder.c",
            "vendor/celt/cwrs.c",
            "vendor/celt/entcode.c",
            "vendor/celt/entdec.c",
            "vendor/celt/entenc.c",
            "vendor/celt/kiss_fft.c",
            "vendor/celt/laplace.c",
            "vendor/celt/mathops.c",
            "vendor/celt/mdct.c",
            "vendor/celt/modes.c",
            "vendor/celt/pitch.c",
            "vendor/celt/celt_lpc.c",
            "vendor/celt/quant_bands.c",
            "vendor/celt/rate.c",
            "vendor/celt/vq.c",
            "vendor/celt/arm/celt_neon_intr.c",
            "vendor/celt/arm/pitch_neon_intr.c",
            "vendor/silk/CNG.c",
            "vendor/silk/code_signs.c",
            "vendor/silk/init_decoder.c",
            "vendor/silk/decode_core.c",
            "vendor/silk/decode_frame.c",
            "vendor/silk/decode_parameters.c",
            "vendor/silk/decode_indices.c",
            "vendor/silk/decode_pulses.c",
            "vendor/silk/decoder_set_fs.c",
            "vendor/silk/dec_API.c",
            "vendor/silk/enc_API.c",
            "vendor/silk/encode_indices.c",
            "vendor/silk/encode_pulses.c",
            "vendor/silk/gain_quant.c",
            "vendor/silk/interpolate.c",
            "vendor/silk/LP_variable_cutoff.c",
            "vendor/silk/NLSF_decode.c",
            "vendor/silk/NSQ.c",
            "vendor/silk/NSQ_del_dec.c",
            "vendor/silk/PLC.c",
            "vendor/silk/shell_coder.c",
            "vendor/silk/tables_gain.c",
            "vendor/silk/tables_LTP.c",
            "vendor/silk/tables_NLSF_CB_NB_MB.c",
            "vendor/silk/tables_NLSF_CB_WB.c",
            "vendor/silk/tables_other.c",
            "vendor/silk/tables_pitch_lag.c",
            "vendor/silk/tables_pulses_per_block.c",
            "vendor/silk/VAD.c",
            "vendor/silk/control_audio_bandwidth.c",
            "vendor/silk/quant_LTP_gains.c",
            "vendor/silk/VQ_WMat_EC.c",
            "vendor/silk/HP_variable_cutoff.c",
            "vendor/silk/NLSF_encode.c",
            "vendor/silk/NLSF_VQ.c",
            "vendor/silk/NLSF_unpack.c",
            "vendor/silk/NLSF_del_dec_quant.c",
            "vendor/silk/process_NLSFs.c",
            "vendor/silk/stereo_LR_to_MS.c",
            "vendor/silk/stereo_MS_to_LR.c",
            "vendor/silk/check_control_input.c",
            "vendor/silk/control_SNR.c",
            "vendor/silk/init_encoder.c",
            "vendor/silk/control_codec.c",
            "vendor/silk/A2NLSF.c",
            "vendor/silk/ana_filt_bank_1.c",
            "vendor/silk/biquad_alt.c",
            "vendor/silk/bwexpander_32.c",
            "vendor/silk/bwexpander.c",
            "vendor/silk/debug.c",
            "vendor/silk/decode_pitch.c",
            "vendor/silk/inner_prod_aligned.c",
            "vendor/silk/lin2log.c",
            "vendor/silk/log2lin.c",
            "vendor/silk/LPC_analysis_filter.c",
            "vendor/silk/LPC_inv_pred_gain.c",
            "vendor/silk/table_LSF_cos.c",
            "vendor/silk/NLSF2A.c",
            "vendor/silk/NLSF_stabilize.c",
            "vendor/silk/NLSF_VQ_weights_laroia.c",
            "vendor/silk/pitch_est_tables.c",
            "vendor/silk/resampler.c",
            "vendor/silk/resampler_down2_3.c",
            "vendor/silk/resampler_down2.c",
            "vendor/silk/resampler_private_AR2.c",
            "vendor/silk/resampler_private_down_FIR.c",
            "vendor/silk/resampler_private_IIR_FIR.c",
            "vendor/silk/resampler_private_up2_HQ.c",
            "vendor/silk/resampler_rom.c",
            "vendor/silk/sigm_Q15.c",
            "vendor/silk/sort.c",
            "vendor/silk/sum_sqr_shift.c",
            "vendor/silk/stereo_decode_pred.c",
            "vendor/silk/stereo_encode_pred.c",
            "vendor/silk/stereo_find_predictor.c",
            "vendor/silk/stereo_quant_pred.c",
            "vendor/silk/LPC_fit.c",
            "vendor/silk/float/apply_sine_window_FLP.c",
            "vendor/silk/float/corrMatrix_FLP.c",
            "vendor/silk/float/encode_frame_FLP.c",
            "vendor/silk/float/find_LPC_FLP.c",
            "vendor/silk/float/find_LTP_FLP.c",
            "vendor/silk/float/find_pitch_lags_FLP.c",
            "vendor/silk/float/find_pred_coefs_FLP.c",
            "vendor/silk/float/LPC_analysis_filter_FLP.c",
            "vendor/silk/float/LTP_analysis_filter_FLP.c",
            "vendor/silk/float/LTP_scale_ctrl_FLP.c",
            "vendor/silk/float/noise_shape_analysis_FLP.c",
            "vendor/silk/float/process_gains_FLP.c",
            "vendor/silk/float/regularize_correlations_FLP.c",
            "vendor/silk/float/residual_energy_FLP.c",
            "vendor/silk/float/warped_autocorrelation_FLP.c",
            "vendor/silk/float/wrappers_FLP.c",
            "vendor/silk/float/autocorrelation_FLP.c",
            "vendor/silk/float/burg_modified_FLP.c",
            "vendor/silk/float/bwexpander_FLP.c",
            "vendor/silk/float/energy_FLP.c",
            "vendor/silk/float/inner_product_FLP.c",
            "vendor/silk/float/k2a_FLP.c",
            "vendor/silk/float/LPC_inv_pred_gain_FLP.c",
            "vendor/silk/float/pitch_analysis_core_FLP.c",
            "vendor/silk/float/scale_copy_vector_FLP.c",
            "vendor/silk/float/scale_vector_FLP.c",
            "vendor/silk/float/schur_FLP.c",
            "vendor/silk/float/sort_FLP.c",
            "vendor/silk/arm/biquad_alt_neon_intr.c",
            "vendor/silk/arm/LPC_inv_pred_gain_neon_intr.c",
            "vendor/silk/arm/NSQ_del_dec_neon_intr.c",
            "vendor/silk/arm/NSQ_neon.c"
            ],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("."),
                .headerSearchPath("vendor"),
                .headerSearchPath("vendor/include"),
                .headerSearchPath("vendor/celt"),
                .headerSearchPath("vendor/silk"),
                .headerSearchPath("vendor/silk/float"),
                .headerSearchPath("vendor/src"),
                .define("HAVE_CONFIG_H", to: "1"),
                // Required by libopus itself.
                .define("OPUS_BUILD", to: "1"),
                // macOS has C99 lrint/lrintf; without these opus falls back to a
                // slower, less accurate C cast for its float-to-int conversion.
                .define("HAVE_LRINT", to: "1"),
                .define("HAVE_LRINTF", to: "1"),
                // Thread-safe stack allocation via C99 variable-length arrays,
                // which the play path relies on: the decoder runs on the core's
                // audio thread with no lock. The alternative pseudo-stack is not
                // thread-safe.
                .define("VAR_ARRAYS", to: "1"),
                // Every Apple-silicon Mac has NEON, so presume it: the *_INTR
                // sources above are compiled in and called directly, and the
                // RTCD dispatch machinery stays out of the build entirely.
                .define("OPUS_ARM_MAY_HAVE_NEON_INTR", to: "1"),
                .define("OPUS_ARM_PRESUME_NEON_INTR", to: "1")
            ]
        ),
        // moonlight-common-c, compiled from the submodule at the repository root
        // (reached through the `vendor` symlink). PlatformCrypto.c is excluded;
        // MoonlightCrypto provides the symbols the core uses natively. Pairing.c
        // is excluded too: Serval pairs in Swift, and it needs Expat and OpenSSL.
        .target(
            name: "CMoonlight",
            path: "Sources/CMoonlight",
            exclude: [
                "vendor/src/Pairing.c",
                "vendor/src/PlatformCrypto.c"
            ],
            sources: [
                "vendor/src",
                // enet, minus win32.c: that file's whole body sits inside
                // #if defined(_WIN32) and compiles to an empty object here.
                "vendor/enet/callbacks.c",
                "vendor/enet/compress.c",
                "vendor/enet/host.c",
                "vendor/enet/list.c",
                "vendor/enet/packet.c",
                "vendor/enet/peer.c",
                "vendor/enet/protocol.c",
                "vendor/enet/unix.c",
                "vendor/nanors/rs.c",
                "vendor/nanors/deps/obl/oblas_common.c",
                "vendor/nanors/deps/obl/oblas_lite.c"
            ],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("shim-include"),
                .headerSearchPath("vendor/src"),
                .headerSearchPath("vendor/enet/include"),
                .headerSearchPath("vendor/nanors"),
                .headerSearchPath("vendor/nanors/deps"),
                .headerSearchPath("vendor/nanors/deps/obl"),
                // Feature defines enet's CMake configure step would detect on Darwin.
                .define("HAS_SOCKLEN_T"),
                .define("HAS_FCNTL"),
                .define("HAS_IOCTL"),
                .define("HAS_POLL"),
                .define("HAS_GETADDRINFO"),
                .define("HAS_GETNAMEINFO"),
                .define("HAS_INET_PTON"),
                .define("HAS_INET_NTOP"),
                .define("HAS_MSGHDR_FLAGS"),
                .define("__APPLE_USE_RFC_3542"),
                .define("LC_DEBUG", .when(configuration: .debug))
            ]
        ),
        // Native implementation of moonlight-common-c's PlatformCrypto interface.
        // AES-GCM via CryptoKit, streaming AES-CBC via CommonCrypto. No OpenSSL.
        .target(
            name: "MoonlightCrypto",
            path: "Sources/MoonlightCrypto"
        ),
        // Formats moonlight-common-c's variadic log callback into something
        // Swift can receive. Without it the core's own diagnostics, which are
        // the only account of why a connection failed, are discarded.
        .target(
            name: "CServalLog",
            path: "Sources/CServalLog"
        ),
        .target(
            name: "MoonlightCore",
            dependencies: [
                "CMoonlight",
                "COpus",
                "MoonlightCrypto",
                "CServalLog",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "_CryptoExtras", package: "swift-crypto"),
                .product(name: "X509", package: "swift-certificates")
            ],
            path: "Sources/MoonlightCore"
        ),
        .testTarget(
            name: "MoonlightCoreTests",
            dependencies: [
                "MoonlightCore",
                // The surround tests encode real Opus multistream packets with
                // the vendored codec, the only way to exercise the multistream
                // decoder without a live 5.1/7.1 host.
                "COpus",
                .product(name: "X509", package: "swift-certificates")
            ],
            path: "Tests/MoonlightCoreTests",
            resources: [
                // The Caracal /config fixture the Host setup tests pin the
                // schema contract against, generated from the real
                // config_schema.cpp table rather than typed by hand.
                .copy("Resources")
            ]
        )
    ],
    cLanguageStandard: .gnu11
)
