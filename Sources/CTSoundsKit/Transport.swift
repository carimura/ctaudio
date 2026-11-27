import Foundation

/// Play, stop and record. While playing, a timer hands the engine the next tenth of a second of notes, each stamped
/// with the host time it should sound at, so the timer's own jitter never reaches the audio.
///
/// Safe to call from any thread. The keyboard's events arrive on the MIDI thread through `capture`.
public final class Transport {
    private let engine: AudioEngine
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "ctsounds.transport", qos: .userInteractive)
    private var timer: DispatchSourceTimer?

    /// How far ahead notes are handed over, and how long before the first one playback takes to start.
    static let lookahead = 0.1, lead = 0.05

    // Everything below is guarded by `lock`.
    private var project = Project()
    private var playing = false
    private var recording = false
    /// "At this host time the playhead is at this tick." A new one is added at each jump back to the cycle start,
    /// a little before it happens; the one before it is kept so the playhead is still right until then.
    private var anchors: [(host: UInt64, tick: Double)] = []
    /// Every message due before this tick has been handed to the engine.
    private var scheduledTo = 0.0
    private var stoppedAt = 0.0
    private var metronomeOn = true
    private var recordStart = 0
    private var captured: [(host: UInt64, status: UInt8, d1: UInt8, d2: UInt8)] = []

    public init(engine: AudioEngine) {
        self.engine = engine
    }

    // MARK: State

    public var isPlaying: Bool { lock.lock(); defer { lock.unlock() }; return playing }
    public var isRecording: Bool { lock.lock(); defer { lock.unlock() }; return recording }

    /// The playhead, in ticks. Negative during the count-in.
    public var position: Double {
        lock.lock(); defer { lock.unlock() }
        return playing ? tick(at: HostClock.now()) : stoppedAt
    }

    /// Where the current recording began (the tick after the count-in).
    public var recordingStart: Int { lock.lock(); defer { lock.unlock() }; return recordStart }

    public var metronome: Bool {
        get { lock.lock(); defer { lock.unlock() }; return metronomeOn }
        set { lock.lock(); metronomeOn = newValue; lock.unlock() }
    }

    /// Gives the transport the current project. Edits made while playing are heard within the lookahead.
    public func update(_ project: Project) {
        lock.lock()
        if playing, project.tempo != self.project.tempo {
            // Keep the playhead where it is and carry on at the new tempo.
            let now = HostClock.now()
            anchors = [(now, tick(at: now))]
        }
        self.project = project
        lock.unlock()
    }

    // MARK: Controls

    public func play() {
        lock.lock()
        guard !playing else { lock.unlock(); return }
        start(at: stoppedAt)
        lock.unlock()
        startTimer()
    }

    /// Starts recording at the beginning of the bar the playhead is in, after one bar of count-in.
    public func record() {
        lock.lock()
        guard !playing else { lock.unlock(); return }
        let bar = project.ticksPerBar
        recordStart = Int(max(stoppedAt, 0)) / bar * bar
        captured = []
        recording = true
        start(at: Double(recordStart - bar))
        lock.unlock()
        startTimer()
    }

    /// Stops. After a recording, returns what was played as a clip (nil if nothing was), and the playhead goes back
    /// to where the recording began, ready to hear it.
    @discardableResult
    public func stop() -> Clip? {
        lock.lock()
        guard playing else { lock.unlock(); return nil }
        let now = HostClock.now()
        let stopTick = tick(at: now)
        var clip: Clip?
        if recording {
            let anchor = anchors[0]   // recording never cycles, so there is one anchor
            let delay = HostClock.ticks(engine.outputDelay)
            let events = captured.map { event in
                // What the player heard left the speaker `outputDelay` after its time stamp, and they played along
                // with what they heard. Taking the delay back out puts the notes where they were heard.
                CapturedEvent(tick: Int(tick(at: event.host > delay ? event.host - delay : event.host, anchor: anchor).rounded()),
                              status: event.status, d1: event.d1, d2: event.d2)
            }
            clip = Clip.recorded(events, recordStart: recordStart, stop: Int(stopTick), ticksPerBar: project.ticksPerBar)
        }
        stoppedAt = recording ? Double(recordStart) : max(stopTick, 0)
        playing = false
        recording = false
        captured = []
        lock.unlock()
        timer?.cancel()
        timer = nil
        engine.flushAll()
        return clip
    }

    /// Moves the playhead. While playing, playback carries on from there.
    public func seek(to tick: Double) {
        lock.lock()
        let wasPlaying = playing
        if playing, !recording {
            anchors = [(HostClock.now() + HostClock.ticks(Self.lead), tick)]
            scheduledTo = tick
        } else if !playing {
            stoppedAt = max(tick, 0)
        }
        lock.unlock()
        if wasPlaying { engine.flushAll() }
    }

    /// The keyboard played something. Called on the MIDI thread; kept only while recording.
    public func capture(_ status: UInt8, _ d1: UInt8, _ d2: UInt8, at host: UInt64) {
        lock.lock()
        if recording { captured.append((host, status, d1, d2)) }
        lock.unlock()
    }

    // MARK: Scheduling

    private var ticksPerSecond: Double { project.tempo / 60 * Double(ticksPerBeat) }

    private func tick(at host: UInt64, anchor: (host: UInt64, tick: Double)) -> Double {
        anchor.tick + HostClock.seconds(from: anchor.host, to: host) * ticksPerSecond
    }

    /// Where the playhead is at a host time: by the newest anchor that has already come into force.
    private func tick(at host: UInt64) -> Double {
        tick(at: host, anchor: anchors.last { $0.host <= host } ?? anchors[0])
    }

    private func hostTime(of tick: Double, anchor: (host: UInt64, tick: Double)) -> UInt64 {
        let seconds = (tick - anchor.tick) / ticksPerSecond
        return seconds >= 0 ? anchor.host + HostClock.ticks(seconds) : anchor.host - min(anchor.host, HostClock.ticks(-seconds))
    }

    /// Call with the lock held.
    private func start(at tick: Double) {
        anchors = [(HostClock.now() + HostClock.ticks(Self.lead), tick)]
        scheduledTo = tick
        playing = true
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.schedule(upTo: HostClock.now() + HostClock.ticks(Self.lookahead)) }
        timer.resume()
        self.timer = timer
    }

    /// Hands the engine every message due before `horizon`. The timer calls this; so does an offline render, with its
    /// own clock.
    func schedule(upTo horizon: UInt64) {
        var out: [(host: UInt64, message: TimedMessage?, accent: Bool)] = []
        lock.lock()
        guard playing, var anchor = anchors.last else { lock.unlock(); return }
        let cycling = project.cycleOn && !recording
        var passes = 0
        while true {
            var to = tick(at: horizon, anchor: anchor)
            let wraps = cycling && scheduledTo < Double(project.cycleEnd) && to >= Double(project.cycleEnd) && passes < 64
            if wraps { to = Double(project.cycleEnd) }
            if to > scheduledTo {
                // Whole ticks: a message at tick n belongs to the range that contains n.
                let from = Int(scheduledTo.rounded(.up)), end = Int(to.rounded(.up))
                for message in project.messages(from: from, to: end, cutAt: cycling ? project.cycleEnd : nil) {
                    out.append((hostTime(of: Double(message.tick), anchor: anchor), message, false))
                }
                var beat = Int((Double(from) / Double(ticksPerBeat)).rounded(.up)) * ticksPerBeat
                while beat < end {
                    // The count-in always clicks, whatever the metronome setting.
                    if metronomeOn || (recording && beat < recordStart) {
                        let inBar = ((beat % project.ticksPerBar) + project.ticksPerBar) % project.ticksPerBar
                        out.append((hostTime(of: Double(beat), anchor: anchor), nil, inBar == 0))
                    }
                    beat += ticksPerBeat
                }
                scheduledTo = to
            }
            guard wraps else { break }
            // Jump back: from the moment the cycle end is reached, the playhead is at the cycle start.
            anchor = (hostTime(of: Double(project.cycleEnd), anchor: anchor), Double(project.cycleStart))
            anchors = [anchors.last!, anchor]
            scheduledTo = Double(project.cycleStart)
            passes += 1
        }
        lock.unlock()
        for item in out {
            if let m = item.message { engine.send(to: m.trackID, m.status, m.d1, m.d2, at: item.host) } else { engine.click(accent: item.accent, at: item.host) }
        }
    }

    // MARK: Offline

    /// Starts playback against an offline engine's clock, where sample 0 is the playhead's current position plus the
    /// usual lead. Follow with `schedule(upTo:)` before each stretch of rendering.
    func playOffline() {
        lock.lock()
        anchors = [(HostClock.offlineStart, stoppedAt)]
        scheduledTo = stoppedAt
        playing = true
        lock.unlock()
    }
}
