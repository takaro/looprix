import AVFoundation
import AudioToolbox

/// Voice processing units (all Apple built-in Audio Units)
enum AudioFX {
    /// Values copied from the Voice Radio preset of a CASTER classroom session:
    /// Gate -50 dB / 1:2, Comp -30 dB / 3.4:1 / Attack 40ms / Release 25ms / Makeup +4 dB /
    /// Below 180 Hz +3 dB, Above 2.5 kHz +1 dB / Final -5.9 dB (uses the common limiter on the call side).
    static func voiceChain() -> [AVAudioUnitEffect] {
        let dyn = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_DynamicsProcessor,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
        let u = dyn.audioUnit
        func set(_ id: AudioUnitParameterID, _ v: Float) { AudioUnitSetParameter(u, id, kAudioUnitScope_Global, 0, v, 0) }
        set(kDynamicsProcessorParam_Threshold, -30)
        // Apple uses HeadRoom (how many dB to fit from threshold to 0 dBFS) instead of ratio. 30 dB ÷ 3.4 ≒ 8.8 dB
        set(kDynamicsProcessorParam_HeadRoom, 30 / 3.4)
        set(kDynamicsProcessorParam_ExpansionThreshold, -50)
        set(kDynamicsProcessorParam_ExpansionRatio, 2)
        set(kDynamicsProcessorParam_AttackTime, 0.04)
        set(kDynamicsProcessorParam_ReleaseTime, 0.025)
        set(kDynamicsProcessorParam_OverallGain, 4 - 5.9)
        let eq = AVAudioUnitEQ(numberOfBands: 2)
        let lo = eq.bands[0], hi = eq.bands[1]
        lo.filterType = .lowShelf; lo.frequency = 180; lo.gain = 3; lo.bypass = false
        hi.filterType = .highShelf; hi.frequency = 2500; hi.gain = 1; hi.bypass = false
        return [dyn, eq]
    }

    /// mainMixer → (Apple PeakLimiter) → Output. Returns the inserted limiter.
    @discardableResult
    static func insertLimiter(_ e: AVAudioEngine) throws -> AVAudioUnitEffect {
        let desc = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        let lim = AVAudioUnitEffect(audioComponentDescription: desc)
        let fmt = e.mainMixerNode.outputFormat(forBus: 0)
        e.attach(lim)
        try guarded("insert limiter") { e.disconnectNodeOutput(e.mainMixerNode) }
        try e.link(e.mainMixerNode, to: lim, format: fmt)
        try e.link(lim, to: e.outputNode, format: fmt)
        // Fast attack and fast release (to prevent unnatural crushing of speech).
        AudioUnitSetParameter(lim.audioUnit, kLimiterParam_AttackTime, kAudioUnitScope_Global, 0, 0.002, 0)
        AudioUnitSetParameter(lim.audioUnit, kLimiterParam_DecayTime, kAudioUnitScope_Global, 0, 0.05, 0)
        AudioUnitSetParameter(lim.audioUnit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, 0, 0)
        return lim
    }
}
