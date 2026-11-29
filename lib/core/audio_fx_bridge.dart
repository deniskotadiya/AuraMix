import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'dps_engine.dart';
import '../models/acoustic_profile.dart';

class AudioFxBridge {
  AudioFxBridge._();
  static final AudioFxBridge instance = AudioFxBridge._();

  static const MethodChannel _channel = MethodChannel('com.squareinfosoft.auramix/audiofx');
  int? _currentSessionId;
  bool _initialized = false;

  /// Initializes default session 0 (global Android media mix) so DSP effects are active immediately
  void initDefault() {
    if (!Platform.isAndroid) return;
    attachToSession(0);
  }

  void attachToSession(int? sessionId) {
    if (!Platform.isAndroid) return;
    final targetSession = (sessionId != null && sessionId >= 0) ? sessionId : 0;
    if (_currentSessionId == targetSession && _initialized) {
      syncEffects();
      return;
    }

    _currentSessionId = targetSession;
    _initialized = true;

    _channel.invokeMethod('initSession', {'sessionId': targetSession}).then((_) {
      debugPrint('[AudioFxBridge] Attached native DSP audiofx to session $targetSession');
      syncEffects();
    }).catchError((e) {
      debugPrint('[AudioFxBridge] initSession error: $e');
    });
  }

  void syncEffects() {
    if (!Platform.isAndroid) return;
    if (!_initialized) {
      initDefault();
      return;
    }

    final dps = DPSEngine.instance;
    final active = dps.activePreset;

    if (!dps.dpsEnabled) {
      _channel.invokeMethod('setEnabled', {'enabled': false}).catchError((_) {});
      return;
    }

    _channel.invokeMethod('setEnabled', {'enabled': true}).catchError((_) {});

    // 1. Calculate DJ Frequency Isolators, Vocals, Instruments & EQ
    // Range is -1500 mB (-15 dB) to +1500 mB (+15 dB)
    final isLowKilled = active.bassGain <= -11.0;
    final isMidKilled = active.musicGain <= -11.0;
    final isVocalKilled = active.vocalGain <= -11.0;
    final isHighKilled = active.trebleGain <= -11.0;
    final isKaraoke = active.karaokeEnabled;

    // Band 0 (~60 Hz: Sub-bass, Deep Kick, 808s)
    int band0;
    if (isLowKilled) {
      band0 = -1500; // 100% kill of sub-bass
    } else if (active.bassGain < 0) {
      band0 = ((active.eqBands[0] * 100) + (active.bassGain * 125)).round().clamp(-1500, 1500);
    } else {
      band0 = ((active.eqBands[0] * 100) + (active.bassGain * 120) + (active.bassBoost * 450)).round().clamp(-1500, 1500);
    }

    // Band 1 (~230 Hz: Bass punch, Low-mids & Rhythm)
    int band1;
    if (isLowKilled) {
      band1 = -1500; // 100% kill of bass punch
    } else if (active.bassGain < 0) {
      band1 = ((active.eqBands[2] * 100) + (active.bassGain * 125)).round().clamp(-1500, 1500);
    } else {
      final bassContrib = active.bassGain * 100;
      final midContrib = active.musicGain * 40;
      band1 = ((active.eqBands[2] * 100) + bassContrib + midContrib).round().clamp(-1500, 1500);
    }

    // Band 2 (~910 Hz: Mid-body, Vocals, Words Presence, Guitars)
    int band2;
    if (isMidKilled && isVocalKilled) {
      band2 = -1500;
    } else if (isKaraoke) {
      band2 = -1500; // Notch out lead vocal formant for karaoke
    } else if (isVocalKilled) {
      band2 = -1350 + (active.musicGain * 30).round();
    } else if (isMidKilled) {
      band2 = -1300 + (active.vocalGain * 30).round();
    } else {
      final midContrib = (active.musicGain * 60).round();
      final vocalContrib = (active.vocalGain * 70).round();
      band2 = ((active.eqBands[4] * 100) + midContrib + vocalContrib).round().clamp(-1500, 1500);
    }

    // Band 3 (~3.6 kHz: Vocal presence, Speech clarity, Snare attack, High-mids)
    int band3;
    if (isMidKilled && isHighKilled) {
      band3 = -1500;
    } else if (isVocalKilled) {
      band3 = -1400; // Kill vocal presence & harmonics
    } else if (isKaraoke) {
      band3 = -1100 + (active.trebleGain * 40).round();
    } else if (isHighKilled) {
      band3 = -1200 + (active.musicGain * 30).round();
    } else {
      final vocalContrib = (active.vocalGain * 80).round();
      final midContrib = (active.musicGain * 40).round();
      final highContrib = (active.trebleGain * 50).round();
      band3 = ((active.eqBands[6] * 100) + vocalContrib + midContrib + highContrib + (active.clarity * 250)).round().clamp(-1500, 1500);
    }

    // Band 4 (~14 kHz: Highs, Air, Cymbals, Shimmer)
    int band4;
    if (isHighKilled) {
      band4 = -1500; // 100% kill of highs
    } else if (active.trebleGain < 0) {
      band4 = ((active.eqBands[9] * 100) + (active.trebleGain * 125)).round().clamp(-1500, 1500);
    } else {
      band4 = ((active.eqBands[9] * 100) + (active.trebleGain * 120) + (active.tubeWarmth * 200)).round().clamp(-1500, 1500);
    }

    _channel.invokeMethod('setEqualizerBands', {
      'levels': [band0, band1, band2, band3, band4],
    }).catchError((e) => debugPrint('[AudioFxBridge] setEqualizerBands error: $e'));

    // 2. Hardware BassBoost strength (0 to 1000)
    int bassFactor;
    if (isLowKilled || active.bassGain <= -6.0) {
      bassFactor = 0; // Completely off
    } else {
      final base = active.bassBoost;
      final extraGain = active.bassGain > 0 ? (active.bassGain / 12.0) * 0.35 : 0.0;
      final carExtra = dps.activeDeviceProfileType == AcousticProfileType.car ? 0.25 : 0.0;
      bassFactor = (((base + extraGain + carExtra) * 1000).round()).clamp(0, 1000);
    }
    _channel.invokeMethod('setBassBoost', {'strength': bassFactor}).catchError((_) {});

    // 3. Hardware Virtualizer (3D Spatializer & Soundstage Widening)
    int virtualizerFactor;
    if (isKaraoke) {
      virtualizerFactor = 1000;
    } else {
      final carExtra = dps.activeDeviceProfileType == AcousticProfileType.car ? 0.20 : 0.0;
      virtualizerFactor = (((active.surround3D + carExtra) * 1000).round()).clamp(0, 1000);
    }
    _channel.invokeMethod('setVirtualizer', {'strength': virtualizerFactor}).catchError((_) {});

    // 4. Dynamic Loudness & Compression (makes music loud, punchy and full in vehicle cabins)
    int loudnessGain;
    if (dps.activeDeviceProfileType == AcousticProfileType.car) {
      loudnessGain = (700 + (active.compressor * 800) + (active.clarity * 500)).round().clamp(500, 2200);
    } else {
      loudnessGain = ((active.compressor * 800) + (active.clarity * 600)).round().clamp(0, 1600);
    }
    _channel.invokeMethod('setLoudness', {'gain': loudnessGain}).catchError((_) {});

    // 5. Environmental Reverb Preset
    int revPreset = 0;
    switch (active.reverbType) {
      case 'Studio':
        revPreset = 1;
        break;
      case 'Club':
        revPreset = 2;
        break;
      case 'Arena':
        revPreset = 3;
        break;
      case 'Cathedral':
        revPreset = 4;
        break;
      default:
        revPreset = 0;
    }
    _channel.invokeMethod('setReverb', {'preset': revPreset}).catchError((_) {});
  }
}
