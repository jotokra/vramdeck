/// ComfyUI API prompt graph builders and cinematographic video style presets
/// for Qwen-Image 2.1 Omni v0.2, LTX-2.5 (single-scene and multi-scene), and
/// Wan 2.2 I2V workflows.
library;

/// Visual theme preset wired into ComfyUI workflows as a dedicated
/// `PrimitiveStringMultiline` style node concatenated with the user's prompt.
class VideoStylePreset {
  /// Stable preset identifier (`none`, `anime`, `real`, `cyberpunk`,
  /// `medieval`, `horror`, or `fantasy`).
  final String id;

  /// Full display label shown in workflow node titles and tooltips.
  final String label;

  /// Compact chip label rendered in Quick Studio's style selector.
  final String shortTag;

  /// Natural-language cinematographic description injected into the ComfyUI
  /// `style_prompt` node when selected.
  final String prompt;

  /// Creates a [VideoStylePreset].
  const VideoStylePreset({
    required this.id,
    required this.label,
    required this.shortTag,
    required this.prompt,
  });

  /// Sentinel preset that passes only the user's raw prompt without a style node.
  static const VideoStylePreset none = VideoStylePreset(
    id: 'none',
    label: 'None (Raw Prompt)',
    shortTag: 'None',
    prompt: '',
  );

  /// All built-in video style presets ordered for UI display.
  static const List<VideoStylePreset> all = [
    none,
    VideoStylePreset(
      id: 'anime',
      label: 'Anime',
      shortTag: 'Anime',
      prompt:
          'Rendered in high-budget modern Japanese theatrical anime style with expressive hand-drawn linework, '
          'luminous cel-shaded lighting, rich painterly backgrounds, subtle film grain, flowing hair and cloth '
          'animation, natural atmospheric depth, and fluid 24fps cinematic anime camera movement.',
    ),
    VideoStylePreset(
      id: 'real',
      label: 'Real (Photorealistic)',
      shortTag: 'Real',
      prompt:
          'Captured as authentic live-action cinema on a 35mm full-frame camera with natural anamorphic depth of '
          'field, true-to-life skin textures and fabric folds, physically accurate ambient daylight or practical '
          'lighting, subtle handheld camera breathing, organic micro-movements, and realistic filmic color science '
          'with zero synthetic gloss.',
    ),
    VideoStylePreset(
      id: 'cyberpunk',
      label: 'Cyberpunk',
      shortTag: 'Cyberpunk',
      prompt:
          'Set in a rain-slicked futuristic cyberpunk metropolis illuminated by vibrant neon magenta, electric cyan, '
          'and warm sodium-vapor signage reflecting across wet asphalt and brushed chrome surfaces, drifting '
          'street-level steam and volumetric haze, high-contrast nocturnal cinematography, gritty weathered '
          'high-tech textures, and smooth atmospheric tracking camera motion.',
    ),
    VideoStylePreset(
      id: 'medieval',
      label: 'Medieval',
      shortTag: 'Medieval',
      prompt:
          'Set in a grounded historical medieval world with weathered oak timber, rough-hewn stone walls, '
          'hand-forged iron, heavy woven wool and worn leather garments, warm flickering torchlight and diffused '
          'overcast daylight filtering through drifting hearth smoke and morning mist, rich tactile period detail, '
          'and deliberate natural cinematic camera pacing.',
    ),
    VideoStylePreset(
      id: 'horror',
      label: 'Horror Setting',
      shortTag: 'Horror',
      prompt:
          'Filmed as an unsettling atmospheric horror scene shrouded in dim, oppressive shadow with pale cold '
          'moonlight or a single flickering practical light source casting long creeping shadows, subtle drifting '
          'dust and damp fog, tense slow-creeping camera movement, eerie stillness broken by subtle unnerving '
          'motion, muted desaturated tones, and gritty 35mm cinema texture.',
    ),
    VideoStylePreset(
      id: 'fantasy',
      label: 'Fantasy',
      shortTag: 'Fantasy',
      prompt:
          'Set in a breathtaking high-fantasy realm bathed in warm golden-hour god rays and ethereal luminous mist, '
          'intricate carved ancient stonework and lush living foliage, subtle drifting embers and faint magical '
          'motes suspended in the air, rich painterly cinema lighting, sweeping natural depth of field, and smooth '
          'epic camera motion.',
    ),
  ];

  /// Returns the built-in [VideoStylePreset] matching [id], falling back to [none].
  static VideoStylePreset byId(String id) {
    return all.firstWhere((s) => s.id == id, orElse: () => none);
  }
}

/// Verified ComfyUI 0.50.0 API prompt graph builders matched to local models on `D:\AI\ComfyUI\models\`.
class ComfyWorkflowBuilders {
  /// Qwen-Image 2.1 Uncensored Omni v0.2 4-Step Turbo (T2I and optional Reference Image I2I).
  static Map<String, dynamic> buildQwenOmniImageGraph({
    required String prompt,
    String negativePrompt = '',
    int width = 1024,
    int height = 1024,
    required int seed,
    String? uploadedReferenceImage,
  }) {
    final isI2i = uploadedReferenceImage != null && uploadedReferenceImage.trim().isNotEmpty;
    final graph = <String, dynamic>{
      '3': {
        'class_type': 'CLIPLoaderGGUF',
        'inputs': {
          'clip_name': 'Qwen-Image-2.1-Turbo-Uncensored-AD-Q6_K.gguf',
          'type': 'qwen_image',
        },
      },
      '4': {
        'class_type': 'VAELoader',
        'inputs': {
          'vae_name': 'qwen_image_2.1_vae_bf16.safetensors',
        },
      },
      '10': {
        'class_type': 'UnetLoaderGGUF',
        'inputs': {
          'unet_name': 'qwen-image-2.1-omni-v0.2-Q6_K.gguf',
        },
      },
      '11': {
        'class_type': 'LoraLoaderModelOnly',
        'inputs': {
          'model': ['10', 0],
          'lora_name': 'chatrlabs-omni-turbo-v0.2-4step-fp32.safetensors',
          'strength_model': 1.0,
        },
      },
      '12': {
        'class_type': 'QwenImage21Cache',
        'inputs': {
          'model': ['11', 0],
          'device': 'auto',
          'dtype': 'default',
        },
      },
      '13': {
        'class_type': 'ModelSamplingFlux',
        'inputs': {
          'model': ['12', 0],
          'max_shift': 0.6935483870967742,
          'base_shift': 0.5,
          'width': width,
          'height': height,
        },
      },
      '5': {
        'class_type': 'TextEncodeQwenImage21',
        'inputs': <String, dynamic>{
          'clip': ['3', 0],
          'prompt': prompt,
          'negative_prompt': negativePrompt,
          'resolution': 1024,
          if (isI2i) 'images.image_1': ['2', 0],
          if (isI2i) 'vae': ['4', 0],
        },
      },
      '9': {
        'class_type': 'EmptyLatentImage',
        'inputs': {
          'width': width,
          'height': height,
          'batch_size': 1,
        },
      },
      '14': {
        'class_type': 'KSampler',
        'inputs': {
          'model': ['13', 0],
          'positive': ['5', 0],
          'negative': ['5', 1],
          'latent_image': ['9', 0],
          'seed': seed,
          'steps': 4,
          'cfg': 1.0,
          'sampler_name': 'er_sde',
          'scheduler': 'simple',
          'denoise': 1.0,
        },
      },
      '15': {
        'class_type': 'VAEDecode',
        'inputs': {
          'samples': ['14', 0],
          'vae': ['4', 0],
        },
      },
      '16': {
        'class_type': 'SaveImage',
        'inputs': {
          'images': ['15', 0],
          'filename_prefix': isI2i ? 'omni-v0.2-4step-i2i' : 'omni-v0.2-4step-t2i',
        },
      },
    };

    if (isI2i) {
      graph['1'] = {
        'class_type': 'LoadImage',
        'inputs': {'image': uploadedReferenceImage},
      };
      graph['2'] = {
        'class_type': 'JoinImageWithAlpha',
        'inputs': {
          'image': ['1', 0],
          'alpha': ['1', 1],
        },
      };
    }

    return graph;
  }

  /// Composes LTX-2.5 user prompt: plain caption when only visual text is provided,
  /// or structured `[VISUAL]` / `[SPEECH]` / `[SOUNDS]` sections when audio/speech cues are added.
  static String composeLtx25Prompt({
    required String visual,
    String speech = '',
    String sounds = '',
  }) {
    final v = visual.trim();
    final sp = speech.trim();
    final so = sounds.trim();
    if (sp.isEmpty && so.isEmpty) return v;
    final parts = <String>[];
    if (v.isNotEmpty) parts.add('[VISUAL] $v');
    if (sp.isNotEmpty) parts.add('[SPEECH] $sp');
    if (so.isNotEmpty) parts.add('[SOUNDS] $so');
    return parts.join('\n');
  }

  /// Aligns a frame count to LTX-2.5's 8k+1 temporal VAE grid (min 9).
  static int alignLtxFrames(int frames) {
    return (((frames - 1) ~/ 8) * 8 + 1).clamp(9, 1025);
  }

  /// Computes evenly-spaced target frame indices for `sceneCount` ordered reference images
  /// across `alignedFrames` (0 for Scene 1, evenly spaced up to `alignedFrames - 1` for Scene N).
  static List<int> computeSceneFrameIndices(int sceneCount, int alignedFrames) {
    if (sceneCount <= 0) return const [];
    if (sceneCount == 1) return const [0];
    final maxFrame = (alignedFrames - 1).clamp(0, 1024);
    return [
      for (var i = 0; i < sceneCount; i++) ((i * maxFrame) / (sceneCount - 1)).round().clamp(0, maxFrame),
    ];
  }

  static int _alignDown(int value, int multiple, int minVal) {
    final aligned = (value ~/ multiple) * multiple;
    return aligned < minVal ? minVal : aligned;
  }

  /// Wires dedicated `PrimitiveStringMultiline` nodes for User Prompt + Style Preset Prompt
  /// and joins them via `StringConcatenate` when a style preset is active.
  /// Returns the ComfyUI node link `['<node_id>', 0]` for the final prompt string.
  static List<dynamic> _attachPromptAndStyleNodes(
    Map<String, dynamic> graph, {
    required String userPrompt,
    required String stylePresetId,
    String? stylePromptOverride,
  }) {
    final preset = VideoStylePreset.byId(stylePresetId);
    final styleText = (stylePromptOverride != null && stylePromptOverride.trim().isNotEmpty)
        ? stylePromptOverride.trim()
        : preset.prompt.trim();

    graph['user_prompt'] = {
      'class_type': 'PrimitiveStringMultiline',
      '_meta': {'title': 'User Scene Prompt'},
      'inputs': {'value': userPrompt},
    };

    if (styleText.isEmpty) {
      return ['user_prompt', 0];
    }

    graph['style_prompt'] = {
      'class_type': 'PrimitiveStringMultiline',
      '_meta': {'title': 'Video Style Preset: ${preset.label}'},
      'inputs': {'value': styleText},
    };

    graph['combined_prompt'] = {
      'class_type': 'StringConcatenate',
      '_meta': {'title': 'Combine User Prompt + Style Theme'},
      'inputs': {
        'string_a': ['user_prompt', 0],
        'string_b': ['style_prompt', 0],
        'delimiter': userPrompt.trim().isEmpty ? '' : ' ',
      },
    };
    return ['combined_prompt', 0];
  }

  /// LTX-2.5 Uncensored v1.1 using the official CCTech LTX-2.5 distilled recipe with:
  /// - Dedicated Style Preset Prompt Node (`PrimitiveStringMultiline` + `StringConcatenate`)
  /// - Unlimited ordered scene reference images:
  ///   - 0 images -> T2V
  ///   - 1 image -> Single-scene I2V (`LTXV25ImgToVideo` holds Frame 0)
  ///   - 2+ images -> Multi-scene storyboard I2V (Scene 1 pins Frame 0 via `LTXV25ImgToVideo`;
  ///     Scenes 2..N are injected at evenly spaced scene keyframes via `LTXVSeparateAVLatent`
  ///     -> chained `LTXVPreprocess` + `LTXVAddGuide` -> `LTXVConcatAVLatent` -> Stage-1
  ///     `LTXV25KSampler("distilled (8 steps)")` -> `LTXV25CropVideoGuide` -> optional
  ///     2× `LTXV25LatentUpscale` + `LTXV25KSampler("refine (3 steps)")` -> `LTXV25AVDecode`).
  static Map<String, dynamic> buildLtx25VideoGraph({
    required String visualPrompt,
    String speechPrompt = '',
    String soundsPrompt = '',
    String negativePrompt =
        'blurry, out of focus, flickering, distorted proportions, unnatural skin tones, artifacts, jittery movement',
    int width = 768,
    int height = 512,
    int frames = 49, // must be 8k + 1 (25, 49, 73, 97, 121, 145, 169, 193, 241, 289)
    double fps = 24.0,
    required int seed,
    String? uploadedStartImage,
    List<String> uploadedSceneImages = const [],
    double sceneStrength = 0.75,
    String stylePresetId = 'none',
    String? stylePromptOverride,
    bool enable2xUpscale = true,
  }) {
    final scenes = <String>[
      for (final s in uploadedSceneImages)
        if (s.trim().isNotEmpty) s.trim(),
    ];
    if (scenes.isEmpty && uploadedStartImage != null && uploadedStartImage.trim().isNotEmpty) {
      scenes.add(uploadedStartImage.trim());
    }

    final isI2v = scenes.isNotEmpty;
    final hasMultiScene = scenes.length > 1;
    final alignedFrames = alignLtxFrames(frames);
    final frameIndices = computeSceneFrameIndices(scenes.length, alignedFrames);
    final userPromptText = composeLtx25Prompt(
      visual: visualPrompt,
      speech: speechPrompt,
      sounds: soundsPrompt,
    );

    // LTXV25ImgToVideo always builds the stage-1 latent at HALF of (width, height),
    // expecting LTXV25LatentUpscale to double it back. When 2× upscale is off, pass 2×
    // dimensions so stage-1 renders directly at the requested (width, height).
    final prepWidth = enable2xUpscale ? _alignDown(width, 64, 512) : _alignDown(width, 32, 256) * 2;
    final prepHeight = enable2xUpscale ? _alignDown(height, 64, 512) : _alignDown(height, 32, 256) * 2;
    final clampedStrength = sceneStrength.clamp(0.1, 1.0);

    final graph = <String, dynamic>{
      '1': {
        'class_type': 'LTXV25ModelsLoader',
        'inputs': {
          'unet_name': 'ltx25_uncensored_v1.1-Q4_K_M.gguf',
          'clip_name': 'gemma4_12b_ltx25_uncensored-Q6_K.gguf',
          'video_vae_name': 'ltx25_uncensored_video_vae.safetensors',
          'audio_vae_name': 'ltx25_uncensored_audio_vae.safetensors',
        },
      },
    };

    final promptLink = _attachPromptAndStyleNodes(
      graph,
      userPrompt: userPromptText,
      stylePresetId: stylePresetId,
      stylePromptOverride: stylePromptOverride,
    );

    if (isI2v) {
      graph['2'] = {
        'class_type': 'LoadImage',
        '_meta': {'title': 'Scene 1 (Frame 0)'},
        'inputs': {'image': scenes.first},
      };
    }

    graph['3'] = {
      'class_type': 'LTXV25ImgToVideo',
      'inputs': <String, dynamic>{
        'model': ['1', 0],
        'clip': ['1', 1],
        'mode': isI2v ? 'i2v' : 't2v',
        'vae': ['1', 2],
        'audio_vae': ['1', 3],
        'prompt': promptLink,
        'negative_prompt': negativePrompt,
        'width': prepWidth,
        'height': prepHeight,
        'length': alignedFrames,
        'frame_rate': fps,
        'batch_size': 1,
        if (isI2v) 'images': ['2', 0],
        if (isI2v) 'image_strength': clampedStrength,
        if (isI2v) 'img_compression': 18,
      },
    };

    List<dynamic> stage1PosRef = ['3', 1];
    List<dynamic> stage1NegRef = ['3', 2];
    List<dynamic> stage1LatentRef = ['3', 3];

    if (hasMultiScene) {
      // Unpack AV latent so LTXVAddGuide can chain Scenes 2..N onto the video stream
      graph['sep_av'] = {
        'class_type': 'LTXVSeparateAVLatent',
        'inputs': {'av_latent': ['3', 3]},
      };
      List<dynamic> curVideoLatent = ['sep_av', 0];
      final audioLatentRef = ['sep_av', 1];

      for (var i = 1; i < scenes.length; i++) {
        final fIdx = frameIndices[i];
        final loadId = 'scene_${i + 1}_img';
        final prepId = 'scene_${i + 1}_prep';
        final guideId = 'scene_${i + 1}_guide';

        graph[loadId] = {
          'class_type': 'LoadImage',
          '_meta': {'title': 'Scene ${i + 1} (Frame $fIdx)'},
          'inputs': {'image': scenes[i]},
        };
        graph[prepId] = {
          'class_type': 'LTXVPreprocess',
          'inputs': {
            'image': [loadId, 0],
            'img_compression': 18,
          },
        };
        graph[guideId] = {
          'class_type': 'LTXVAddGuide',
          '_meta': {'title': 'Inject Scene ${i + 1} @ Frame $fIdx'},
          'inputs': {
            'positive': stage1PosRef,
            'negative': stage1NegRef,
            'vae': ['1', 2],
            'latent': curVideoLatent,
            'image': [prepId, 0],
            'frame_idx': fIdx,
            'strength': clampedStrength,
          },
        };
        stage1PosRef = [guideId, 0];
        stage1NegRef = [guideId, 1];
        curVideoLatent = [guideId, 2];
      }

      graph['concat_av'] = {
        'class_type': 'LTXVConcatAVLatent',
        'inputs': {
          'video_latent': curVideoLatent,
          'audio_latent': audioLatentRef,
        },
      };
      stage1LatentRef = ['concat_av', 0];
    }

    graph['4'] = {
      'class_type': 'LTXV25KSampler',
      'inputs': {
        'model': ['3', 0],
        'positive': stage1PosRef,
        'negative': stage1NegRef,
        'latent_image': stage1LatentRef,
        'seed': seed,
        'schedule': 'distilled (8 steps)',
        'sampler_name': 'euler_ancestral',
        'video_cfg': 1.0,
        'audio_cfg': 1.0,
      },
    };

    List<dynamic> postStage1Pos = stage1PosRef;
    List<dynamic> postStage1Neg = stage1NegRef;
    List<dynamic> postStage1Latent = ['4', 0];

    if (hasMultiScene) {
      // Strip all appended multi-scene guide tokens before upscaling or decoding
      graph['crop_guides'] = {
        'class_type': 'LTXV25CropVideoGuide',
        '_meta': {'title': 'Crop Multi-Scene Guide Tokens'},
        'inputs': {
          'positive': stage1PosRef,
          'negative': stage1NegRef,
          'latent': ['4', 0],
        },
      };
      postStage1Pos = ['crop_guides', 0];
      postStage1Neg = ['crop_guides', 1];
      postStage1Latent = ['crop_guides', 2];
    }

    List<dynamic> decodeLatentRef = postStage1Latent;
    if (enable2xUpscale) {
      graph['5'] = {
        'class_type': 'LatentUpscaleModelLoader',
        'inputs': {'model_name': 'ltx-2.5-latent-spatial-upscaler-x2-bf16-1.0.safetensors'},
      };
      graph['6'] = {
        'class_type': 'LTXV25LatentUpscale',
        'inputs': <String, dynamic>{
          'latent': postStage1Latent,
          'upscale_model': ['5', 0],
          'vae': ['1', 2],
          if (isI2v) 'images': ['2', 0],
          if (isI2v) 'image_strength': 1.0,
          if (isI2v) 'img_compression': 18,
        },
      };
      graph['7'] = {
        'class_type': 'LTXV25KSampler',
        'inputs': {
          'model': ['3', 0],
          'positive': postStage1Pos,
          'negative': postStage1Neg,
          'latent_image': ['6', 0],
          'seed': seed,
          'schedule': 'refine (3 steps)',
          'sampler_name': 'euler_ancestral',
          'video_cfg': 1.0,
          'audio_cfg': 1.0,
        },
      };
      decodeLatentRef = ['7', 0];
    }

    graph['8'] = {
      'class_type': 'LTXV25AVDecode',
      'inputs': {
        'latent': decodeLatentRef,
        'vae': ['1', 2],
        'audio_vae': ['1', 3],
        'fps': ['3', 4],
        'tile_size': 512,
        'overlap': 64,
        'temporal_size': 64,
        'temporal_overlap': 16,
      },
    };

    graph['9'] = {
      'class_type': 'SaveVideo',
      'inputs': {
        'video': ['8', 0],
        'filename_prefix': hasMultiScene
            ? 'video/LTX25_scenes'
            : (isI2v ? 'video/LTX25_i2v' : 'video/LTX25_t2v'),
        'format': 'auto',
        'codec': 'auto',
      },
    };

    return graph;
  }

  /// Wan 2.2 I2V A14B LightX2V 4-Step (High-Noise + Low-Noise GGUF experts)
  /// with dedicated Style Preset Prompt Node support.
  static Map<String, dynamic> buildWan22I2vGraph({
    required String uploadedStartImage,
    required String motionPrompt,
    String negativePrompt = 'static, blurry, distorted, low quality, artifacts',
    int width = 832,
    int height = 480,
    int frames = 49,
    required int seed,
    String stylePresetId = 'none',
    String? stylePromptOverride,
  }) {
    final graph = <String, dynamic>{
      '1': {
        'class_type': 'UnetLoaderGGUF',
        'inputs': {'unet_name': 'wan2.2_i2v_A14b_high_noise_lightx2v_4step_720p_260412-Q4_K_M.gguf'},
      },
      '2': {
        'class_type': 'UnetLoaderGGUF',
        'inputs': {'unet_name': 'wan2.2_i2v_A14b_low_noise_lightx2v_4step_720p_260412-Q4_K_M.gguf'},
      },
      '3': {
        'class_type': 'CLIPLoader',
        'inputs': {
          'clip_name': 'umt5_xxl_fp8_e4m3fn_scaled.safetensors',
          'type': 'wan',
        },
      },
      '4': {
        'class_type': 'VAELoader',
        'inputs': {'vae_name': 'wan_2.1_vae.safetensors'},
      },
      '5': {
        'class_type': 'LoadImage',
        'inputs': {'image': uploadedStartImage},
      },
    };

    final promptLink = _attachPromptAndStyleNodes(
      graph,
      userPrompt: motionPrompt,
      stylePresetId: stylePresetId,
      stylePromptOverride: stylePromptOverride,
    );

    graph.addAll({
      '6': {
        'class_type': 'CLIPTextEncode',
        'inputs': {'clip': ['3', 0], 'text': promptLink},
      },
      '7': {
        'class_type': 'CLIPTextEncode',
        'inputs': {'clip': ['3', 0], 'text': negativePrompt},
      },
      '8': {
        'class_type': 'WanImageToVideo',
        'inputs': {
          'positive': ['6', 0],
          'negative': ['7', 0],
          'vae': ['4', 0],
          'width': width,
          'height': height,
          'length': frames,
          'batch_size': 1,
          'start_image': ['5', 0],
        },
      },
      '9': {
        'class_type': 'KSamplerAdvanced',
        'inputs': {
          'model': ['1', 0],
          'add_noise': 'enable',
          'noise_seed': seed,
          'steps': 4,
          'cfg': 1.0,
          'sampler_name': 'euler',
          'scheduler': 'simple',
          'positive': ['8', 0],
          'negative': ['8', 1],
          'latent_image': ['8', 2],
          'start_at_step': 0,
          'end_at_step': 2,
          'return_with_leftover_noise': 'enable',
        },
      },
      '10': {
        'class_type': 'KSamplerAdvanced',
        'inputs': {
          'model': ['2', 0],
          'add_noise': 'disable',
          'noise_seed': seed,
          'steps': 4,
          'cfg': 1.0,
          'sampler_name': 'euler',
          'scheduler': 'simple',
          'positive': ['8', 0],
          'negative': ['8', 1],
          'latent_image': ['9', 0],
          'start_at_step': 2,
          'end_at_step': 4,
          'return_with_leftover_noise': 'disable',
        },
      },
      '11': {
        'class_type': 'VAEDecode',
        'inputs': {
          'samples': ['10', 0],
          'vae': ['4', 0],
        },
      },
      '12': {
        'class_type': 'CreateVideo',
        'inputs': {
          'images': ['11', 0],
          'fps': 16.0,
        },
      },
      '13': {
        'class_type': 'SaveVideo',
        'inputs': {
          'video': ['12', 0],
          'filename_prefix': 'video/Wan22_i2v',
          'format': 'auto',
          'codec': 'auto',
        },
      },
    });
    return graph;
  }
}
