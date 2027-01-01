use super::*;
use wasapi::{Device, DeviceEnumerator, Direction};
use windows::{
    Win32::{
        Media::Audio::{Endpoints::*, *},
        System::Com::{CLSCTX_ALL, CoTaskMemFree},
    },
    core::{Interface, BOOL, GUID, PCWSTR, PWSTR},
};
use windows_core::implement;
#[path = "router.rs"]
pub mod router;
type Res<T> = std::result::Result<T, Box<dyn std::error::Error>>;

use controls::{font, place, tooltip};
use layout::{green, MUTED, RED, TEXT, tr};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering::SeqCst};
use std::thread;
const MAX_DB: f32 = 999_999.;
// The app session is pinned at this scalar while its audio is captured,
// straightened, and rendered back with makeup gain. The transfer factor was
// measured across the shared engine at the bottom of its volume curve; it
// keeps the restored playback unity even when the endpoint applies dynamics.
const HUSH: f32 = 1e-5;
const HUSH_TRANSFER: f32 = 1.4;
const HUSH_EFFECTIVE: f32 = HUSH * HUSH_TRANSFER;
// Pre-gain gate: captured samples far above the hush floor are never
// multiplied. Post-gain gate: anything that would exceed +12 dBFS is
// silenced before the limiter, so a missed volume reset can never be
// amplified into the endpoint.
const HUSH_GATE: f32 = HUSH * 32.;
const POST_GATE: f32 = 4.0;
const CEILING: f32 = 0.96;
const LOOKAHEAD_S: f32 = 0.005;
const RELEASE_S: f32 = 0.12;
const MAKEUP_SMOOTH_S: f32 = 0.01;
const SETTLE_CLEAN: Duration = Duration::from_millis(200);
const SETTLE_QUIET: Duration = Duration::from_millis(400);
const SETTLE_MAX: Duration = Duration::from_millis(2500);
const DIGITAL: Color32 = Color32::from_rgb(161, 187, 255);
const SOFTWARE_ONLY: Range = Range {
    min: 0.,
    max: 0.,
    step: 1.,
    db: 0.,
};
const GOLD: Color32 = Color32::from_rgb(255, 187, 94);
#[derive(Clone, Copy, PartialEq, Debug)]
struct Range {
    min: f32,
    max: f32,
    step: f32,
    db: f32,
}
fn input_range(volume: &IAudioEndpointVolume) -> Option<Range> {
    let (mut min, mut max, mut step) = (0., 0., 0.);
    unsafe {
        volume.GetVolumeRange(&mut min, &mut max, &mut step).ok()?;
        let db = volume.GetMasterVolumeLevel().ok()?;
        (min.is_finite()
            && max.is_finite()
            && max > min
            && step.is_finite()
            && step > 0.
            && (min..=max).contains(&db))
        .then_some(Range { min, max, step, db })
    }
}
fn mic_boost(d: &Device) -> Option<(IAudioVolumeLevel, Range)> {
    // Follow the physical input towards the capture engine. Never walk
    // through a multiplexer into another input's path.
    unsafe {
        let endpoint: IDeviceTopology = d.as_immdevice().Activate(CLSCTX_ALL, None).ok()?;
        let mut part: IPart = endpoint
            .GetConnector(0)
            .ok()?
            .GetConnectedTo()
            .ok()?
            .cast()
            .ok()?;
        for _ in 0..32 {
            let parts = part.EnumPartsOutgoing().ok()?;
            if parts.GetCount().ok()? != 1 {
                return None;
            }
            part = parts.GetPart(0).ok()?;
            if part.GetSubType().ok()? != windows::Win32::Media::KernelStreaming::KSNODETYPE_VOLUME
            {
                continue;
            }
            let mut raw = std::ptr::null_mut();
            if part
                .Activate(CLSCTX_ALL.0, &IAudioVolumeLevel::IID, Some(&mut raw))
                .is_err()
                || raw.is_null()
            {
                continue;
            }
            let level = IAudioVolumeLevel::from_raw(raw);
            let (mut min, mut max, mut step) = (0., 0., 0.);
            level.GetLevelRange(0, &mut min, &mut max, &mut step).ok()?;
            let db = level.GetLevel(0).ok()?;
            if min >= 0.
                && max.is_finite()
                && max > min
                && step > 0.
                && step.is_finite()
                && (min..=max).contains(&db)
            {
                return Some((level, Range { min, max, step, db }));
            }
        }
        None
    }
}
#[test]
#[ignore = "Read-only enumeration of audio endpoints, no streams opened"]
fn inspect_audio() {
    wasapi::initialize_mta().ok().unwrap();
    {
        let api = DeviceEnumerator::new().unwrap();
        let d = api.get_default_device(Direction::Capture).unwrap();
        let level: IAudioEndpointVolume =
            unsafe { d.as_immdevice().Activate(CLSCTX_ALL, None) }.unwrap();
        assert!(unsafe { level.GetMasterVolumeLevelScalar() }.is_ok());
        println!("Input gain: {:?}", input_range(&level));
        let out = api.get_default_device(Direction::Render).unwrap();
        println!("Sessions: {}", sessions(&out).unwrap().len());
        let levels = mic_boost(&d);
        if let Some((_, r)) = &levels {
            assert!(r.min <= r.db && r.db <= r.max && r.step > 0.);
        }
        println!("Hardware boost: {:?}", mic_boost(&d).map(|p| p.1));
    }
    unsafe {
        wasapi::deinitialize();
    }
}

// COM objects never cross threads. Presentation data and user commands do.
/// Sets the volume of the default Windows output and unmutes it.
/// Never on the window thread, which belongs to another kind of COM apartment.
pub(super) fn set_master(percent: u32) -> Res<()> {
    let _com = Apartment::open()?;
    let device = DeviceEnumerator::new()?.get_default_device(Direction::Render)?;
    unsafe {
        let volume: IAudioEndpointVolume = device.as_immdevice().Activate(CLSCTX_ALL, None)?;
        volume.SetMasterVolumeLevelScalar(percent.min(100) as f32 / 100., std::ptr::null())?;
        volume.SetMute(false, std::ptr::null())?;
    }
    Ok(())
}
struct Apartment;
impl Apartment {
    fn open() -> Res<Self> {
        wasapi::initialize_mta().ok()?;
        Ok(Self)
    }
}
impl Drop for Apartment {
    fn drop(&mut self) {
        unsafe { wasapi::deinitialize() }
    }
}

struct Session {
    pid: u32,
    volume: ISimpleAudioVolume,
    info: IAudioSessionControl2,
}
fn sessions(device: &Device) -> Res<Vec<Session>> {
    unsafe {
        let manager: IAudioSessionManager2 = device.as_immdevice().Activate(CLSCTX_ALL, None)?;
        let list = manager.GetSessionEnumerator()?;
        let mut result = Vec::new();
        for i in 0..list.GetCount()? {
            let Ok(raw) = list.GetSession(i) else {
                continue;
            };
            let Ok(info) = raw.cast::<IAudioSessionControl2>() else {
                continue;
            };
            let Ok(volume) = raw.cast::<ISimpleAudioVolume>() else {
                continue;
            };
            let Ok(pid) = info.GetProcessId() else {
                continue;
            };
            if pid == std::process::id() || info.GetState().ok() == Some(AudioSessionStateExpired) {
                continue;
            }
            result.push(Session { pid, volume, info });
        }
        Ok(result)
    }
}
unsafe fn take_wide(ptr: PWSTR) -> Option<String> {
    let out = if ptr.is_null() {
        None
    } else {
        unsafe { ptr.to_string().ok() }
    };
    unsafe { CoTaskMemFree(Some(ptr.0 as _)) };
    out
}
unsafe fn session_id(info: &IAudioSessionControl2) -> Option<String> {
    let ptr = unsafe { info.GetSessionIdentifier().ok()? };
    unsafe { take_wide(ptr) }
}
unsafe fn session_instance_id(info: &IAudioSessionControl2) -> Option<String> {
    let ptr = unsafe { info.GetSessionInstanceIdentifier().ok()? };
    unsafe { take_wide(ptr) }
}
fn is_hush(volume: f32) -> bool {
    volume.is_finite() && (volume - HUSH).abs() <= HUSH * 0.5
}
fn persist_saved(saved: &HashMap<String, f32>) {
    let _ = write("hush", saved);
}
fn snapshot_saved(saved: &Mutex<HashMap<String, f32>>, s: &Session, fallback: f32) {
    let Some(id) = (unsafe { session_id(&s.info) }) else {
        return;
    };
    let Ok(volume) = (unsafe { s.volume.GetMasterVolume() }) else {
        return;
    };
    let mut map = saved.lock().unwrap();
    if is_hush(volume) {
        map.entry(id).or_insert(if is_hush(fallback) { 1.0 } else { fallback });
    } else {
        map.insert(id, volume.clamp(0., 1.));
    }
    persist_saved(&map);
}
fn restore_tree(
    device: &Device,
    root: u32,
    procs: &HashMap<u32, (String, u32)>,
    saved: &Mutex<HashMap<String, f32>>,
) -> Res<usize> {
    let live = sessions(device)?;
    let mut guard = saved.lock().unwrap();
    let mut restored = 0;
    for s in live
        .into_iter()
        .filter(|s| s.pid == root || contains_process(procs, root, s.pid))
    {
        let id = unsafe { session_id(&s.info) };
        let volume = unsafe { s.volume.GetMasterVolume()? };
        if is_hush(volume) {
            let target = id
                .as_ref()
                .and_then(|i| guard.get(i).copied())
                .unwrap_or(1.0)
                .clamp(0., 1.);
            let target = if target.is_finite() { target } else { 1.0 };
            unsafe { s.volume.SetMasterVolume(target, std::ptr::null())? };
            restored += 1;
        }
        if let Some(id) = id {
            guard.remove(&id);
        }
    }
    persist_saved(&guard);
    Ok(restored)
}
pub(super) fn processes() -> HashMap<u32, (String, u32)> {
    use windows_sys::Win32::{
        Foundation::{CloseHandle, INVALID_HANDLE_VALUE},
        System::Diagnostics::ToolHelp::*,
    };
    let mut map = HashMap::new();
    unsafe {
        let h = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if h == INVALID_HANDLE_VALUE {
            return map;
        }
        let mut p = PROCESSENTRY32W {
            dwSize: size_of::<PROCESSENTRY32W>() as _,
            ..Default::default()
        };
        let mut ok = Process32FirstW(h, &mut p);
        while ok != 0 {
            let n = p
                .szExeFile
                .iter()
                .position(|v| *v == 0)
                .unwrap_or(p.szExeFile.len());
            let name = String::from_utf16_lossy(&p.szExeFile[..n]);
            map.insert(
                p.th32ProcessID,
                (
                    without_exe(&name).to_owned(),
                    p.th32ParentProcessID,
                ),
            );
            ok = Process32NextW(h, &mut p);
        }
        CloseHandle(h);
    }
    map
}
/// Program name without the extension. Office and others use an uppercase `.EXE`.
fn without_exe(name: &str) -> &str {
    let at = name.len().saturating_sub(4);
    match name.get(at..) {
        Some(end) if end.eq_ignore_ascii_case(".exe") => &name[..at],
        _ => name,
    }
}
#[test]
fn program_names_ignore_the_case_of_the_extension() {
    for (name, expected) in [
        ("chrome.exe", "chrome"),
        ("OUTLOOK.EXE", "OUTLOOK"),
        ("Registry", "Registry"),
        ("žž", "žž"),
        ("", ""),
    ] {
        assert_eq!(without_exe(name), expected);
    }
}
fn contains_process(map: &HashMap<u32, (String, u32)>, root: u32, mut pid: u32) -> bool {
    for _ in 0..64 {
        if pid == root {
            return true;
        }
        let Some((_, parent)) = map.get(&pid) else {
            return false;
        };
        if *parent == 0 {
            return false;
        }
        pid = *parent;
    }
    true
}
#[derive(Clone, Default)]
struct Row {
    pid: u32,
    name: String,
    level: u32,
    muted: bool,
    active: bool,
    boostable: bool,
}
#[derive(Default)]
struct View {
    id: String,
    devices: Vec<(String, String)>,
    outputs: Vec<(String, String)>,
    rows: Vec<Row>,
    boost: Option<Range>,
    input: Option<Range>,
    applied: Option<(f32, f32)>,
}
#[derive(Clone, Copy)]
enum Change {
    Read,
    Volume(u32, u32),
    Mute(u32, bool),
    Boost(Plan),
    Stop,
}
struct Request {
    mic: bool,
    id: String,
    action: Change,
}
struct Boost {
    pct: Arc<AtomicU32>,
    failed: Arc<AtomicBool>,
    live: Arc<AtomicBool>,
    worker: Option<thread::JoinHandle<()>>,
}
impl Drop for Boost {
    fn drop(&mut self) {
        self.pct.store(0, SeqCst);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}
struct WorkerGuard {
    live: Arc<AtomicBool>,
}
impl WorkerGuard {
    fn new(live: Arc<AtomicBool>) -> Self {
        live.store(true, SeqCst);
        Self { live }
    }
}
impl Drop for WorkerGuard {
    fn drop(&mut self) {
        self.live.store(false, SeqCst);
    }
}
// Every boosted session is registered for volume/mute/state notifications.
// Callbacks can arrive on any audio-service thread, so they only set a flag
// that the DSP loop polls between wait and packet processing.
#[implement(IAudioSessionEvents)]
struct HushEvents {
    trip: Arc<AtomicBool>,
}
impl IAudioSessionEvents_Impl for HushEvents_Impl {
    fn OnDisplayNameChanged(
        &self,
        _newdisplayname: &PCWSTR,
        _eventcontext: *const GUID,
    ) -> windows::core::Result<()> {
        Ok(())
    }
    fn OnIconPathChanged(
        &self,
        _newiconpath: &PCWSTR,
        _eventcontext: *const GUID,
    ) -> windows::core::Result<()> {
        Ok(())
    }
    fn OnSimpleVolumeChanged(
        &self,
        newvolume: f32,
        newmute: BOOL,
        _eventcontext: *const GUID,
    ) -> windows::core::Result<()> {
        if newmute.as_bool() || !is_hush(newvolume) {
            self.trip.store(true, SeqCst);
        }
        Ok(())
    }
    fn OnChannelVolumeChanged(
        &self,
        _channelcount: u32,
        _newchannelvolumearray: *const f32,
        _changedchannel: u32,
        _eventcontext: *const GUID,
    ) -> windows::core::Result<()> {
        self.trip.store(true, SeqCst);
        Ok(())
    }
    fn OnGroupingParamChanged(
        &self,
        _newgroupingparam: *const GUID,
        _eventcontext: *const GUID,
    ) -> windows::core::Result<()> {
        Ok(())
    }
    fn OnStateChanged(&self, newstate: AudioSessionState) -> windows::core::Result<()> {
        if newstate == AudioSessionStateExpired {
            self.trip.store(true, SeqCst);
        }
        Ok(())
    }
    fn OnSessionDisconnected(
        &self,
        _disconnectreason: AudioSessionDisconnectReason,
    ) -> windows::core::Result<()> {
        self.trip.store(true, SeqCst);
        Ok(())
    }
}
struct SessionEvents {
    trip: Arc<AtomicBool>,
    sink: IAudioSessionEvents,
    controls: HashMap<String, IAudioSessionControl2>,
}
impl SessionEvents {
    fn new() -> Self {
        let trip = Arc::new(AtomicBool::new(false));
        let sink: IAudioSessionEvents = HushEvents {
            trip: trip.clone(),
        }
        .into();
        Self {
            trip,
            sink,
            controls: HashMap::new(),
        }
    }
    fn register(&mut self, key: &str, info: &IAudioSessionControl2) -> Res<()> {
        if self.controls.contains_key(key) {
            return Ok(());
        }
        let control = info.clone();
        unsafe { control.RegisterAudioSessionNotification(&self.sink)? };
        self.controls.insert(key.to_owned(), control);
        Ok(())
    }
    fn keep(&mut self, present: &std::collections::HashSet<String>) {
        let stale: Vec<String> = self
            .controls
            .keys()
            .filter(|key| !present.contains(*key))
            .cloned()
            .collect();
        for key in stale {
            if let Some(control) = self.controls.remove(&key) {
                let _ = unsafe { control.UnregisterAudioSessionNotification(&self.sink) };
            }
        }
    }
    fn clear(&mut self) {
        for (_, control) in self.controls.drain() {
            let _ = unsafe { control.UnregisterAudioSessionNotification(&self.sink) };
        }
    }
}
impl Drop for SessionEvents {
    fn drop(&mut self) {
        self.clear();
    }
}
fn raw_gate_ok(sample: f32) -> bool {
    sample.is_finite() && sample.abs() <= HUSH_GATE
}
fn post_gate_ok(sample: f32) -> bool {
    sample.is_finite() && sample.abs() <= POST_GATE
}
struct RenderGuard<'a> {
    client: &'a wasapi::AudioClient,
    active: bool,
}
impl<'a> RenderGuard<'a> {
    fn new(client: &'a wasapi::AudioClient) -> Self {
        Self {
            client,
            active: false,
        }
    }
    fn ensure(&mut self) -> Res<()> {
        if !self.active {
            self.client.start_stream()?;
            self.active = true;
        }
        Ok(())
    }
}
impl Drop for RenderGuard<'_> {
    fn drop(&mut self) {
        if self.active {
            let _ = self.client.stop_stream();
        }
    }
}
fn makeup_sample(raw: f32, gain: f32) -> f32 {
    if raw_gate_ok(raw) && gain.is_finite() {
        raw * gain
    } else {
        0.
    }
}
fn frame_peak(frame: &[f32]) -> f32 {
    frame.iter().fold(0.0f32, |peak, &s| {
        if s.is_finite() {
            peak.max(s.abs())
        } else {
            f32::INFINITY
        }
    })
}
fn limiter_target(peak: f32) -> f32 {
    if !peak.is_finite() || peak <= CEILING {
        1.0
    } else {
        CEILING / peak
    }
}
struct Limiter {
    channels: usize,
    lookahead: usize,
    release: f32,
    window: std::collections::VecDeque<(u64, f32)>,
    delay: std::collections::VecDeque<f32>,
    gain: f32,
    index: u64,
}
impl Limiter {
    fn new(channels: usize, rate: f32) -> Self {
        let lookahead = ((rate * LOOKAHEAD_S).round() as usize).max(1);
        Self {
            channels,
            lookahead,
            release: (-1.0 / (rate * RELEASE_S).max(1.0)).exp(),
            window: std::collections::VecDeque::with_capacity(lookahead + 1),
            delay: std::collections::VecDeque::with_capacity((lookahead + 1) * channels),
            gain: 1.0,
            index: 0,
        }
    }
    // Every delayed frame is emitted only after its whole lookahead window is
    // known, so the attack reaches the required gain without overshoot.
    fn process(&mut self, block: &mut [f32]) {
        let frames = block.len() / self.channels;
        for i in 0..frames {
            let start = i * self.channels;
            let target = limiter_target(frame_peak(&block[start..start + self.channels]));
            while self.window.back().is_some_and(|(_, v)| *v >= target) {
                self.window.pop_back();
            }
            self.window.push_back((self.index, target));
            let oldest = self.index.saturating_sub(self.lookahead as u64);
            while self.window.front().is_some_and(|(i, _)| *i < oldest) {
                self.window.pop_front();
            }
            let window_min = self.window.front().map_or(1.0, |(_, v)| *v);
            for c in 0..self.channels {
                self.delay.push_back(block[start + c]);
            }
            if self.delay.len() > self.lookahead * self.channels {
                self.gain = if window_min < self.gain {
                    window_min
                } else {
                    (1.0 - (1.0 - self.gain) * self.release).min(window_min)
                };
                for c in 0..self.channels {
                    let x = self
                        .delay
                        .pop_front()
                        .unwrap_or(0.0)
                        * self.gain;
                    block[start + c] = if x.is_finite() {
                        x.clamp(-CEILING, CEILING)
                    } else {
                        0.0
                    };
                }
            } else {
                for c in 0..self.channels {
                    block[start + c] = 0.0;
                }
            }
            self.index += 1;
        }
    }
}
struct HushCapture {
    client: wasapi::AudioClient,
    capture: wasapi::AudioCaptureClient,
    event: wasapi::Handle,
    format: wasapi::WaveFormat,
    channels: usize,
    rate: f32,
}
impl HushCapture {
    fn open(pid: u32) -> Res<Self> {
        use wasapi::{AudioClient, SampleType, StreamMode, WaveFormat};
        let mut client = AudioClient::new_application_loopback_client(pid, true)?;
        let format = WaveFormat::new(32, 32, SampleType::Float, 48000, 2, None);
        client.initialize_client(
            &format,
            Direction::Capture,
            StreamMode::EventsShared {
                autoconvert: false,
                buffer_duration_hns: 200_000,
            },
            None,
        )?;
        let event = client.set_get_eventhandle()?;
        let capture = client.get_audiocaptureclient()?;
        client.start_stream()?;
        let channels = format.get_nchannels() as usize;
        let rate = format.get_samplespersec() as f32;
        Ok(Self {
            client,
            capture,
            event,
            format,
            channels,
            rate,
        })
    }
    fn byte_rate(&self) -> usize {
        self.format.get_blockalign() as usize
    }
}
impl Drop for HushCapture {
    fn drop(&mut self) {
        let _ = self.client.stop_stream();
    }
}
fn watch_sessions(
    device: &str,
    root: u32,
    saved: &Mutex<HashMap<String, f32>>,
    owned: &mut std::collections::HashSet<String>,
    events: &mut SessionEvents,
) -> Res<bool> {
    let procs = processes();
    let api = DeviceEnumerator::new()?;
    let d = api.get_device(device)?;
    let live = sessions(&d)?;
    let mut any = false;
    let mut active = false;
    let mut present = std::collections::HashSet::<String>::new();
    for s in live {
        if s.pid != root && !contains_process(&procs, root, s.pid) {
            continue;
        }
        let id = unsafe { session_id(&s.info) };
        let key = id
            .clone()
            .or_else(|| unsafe { session_instance_id(&s.info) });
        let volume = unsafe { s.volume.GetMasterVolume() };
        let mute = unsafe { s.volume.GetMute() };
        let state = unsafe { s.info.GetState() };
        let (Ok(volume), Ok(mute), Ok(state)) = (volume, mute, state) else {
            if key.as_ref().is_some_and(|k| owned.contains(k)) {
                return Ok(false);
            }
            continue;
        };
        let is_owned = key.as_ref().is_some_and(|k| owned.contains(k));
        if is_owned {
            if !is_hush(volume) || mute.as_bool() {
                return Ok(false);
            }
            if let Some(key) = key.as_ref() {
                events.register(key, &s.info)?;
                present.insert(key.clone());
            }
        } else {
            // A session created after the boost started (or the initial tree
            // on the first watch) joins the hush with its own saved volume.
            snapshot_saved(saved, &s, 1.0);
            if !is_hush(volume) {
                unsafe { s.volume.SetMasterVolume(HUSH, std::ptr::null())? };
            }
            if !mute.as_bool()
                && let Some(key) = key
            {
                events.register(&key, &s.info)?;
                present.insert(key.clone());
                owned.insert(key);
            } else if !is_hush(volume) || mute.as_bool() {
                // A pre-existing muted or unreadable session cannot be
                // safely owned; stop rather than leave a hidden passive copy.
                return Ok(false);
            }
        }
        any = true;
        active |= state == AudioSessionStateActive;
    }
    events.keep(&present);
    Ok(any && active)
}
fn read_packet(
    cap: &HushCapture,
    packet: &mut std::collections::VecDeque<u8>,
    samples: &mut Vec<f32>,
) -> Res<bool> {
    packet.clear();
    let _ = cap.capture.read_from_device_to_deque(packet)?;
    let block = cap.byte_rate();
    samples.clear();
    let bytes = packet.make_contiguous();
    let aligned = bytes.len() / block * block;
    for frame in bytes[..aligned].chunks_exact(4) {
        let value = f32::from_le_bytes(frame.try_into().unwrap());
        samples.push(value);
    }
    Ok(!samples.is_empty())
}
fn hush_transport(
    pid: u32,
    device: &str,
    pct: &AtomicU32,
    failed: &AtomicBool,
    saved: &Mutex<HashMap<String, f32>>,
    cap: &HushCapture,
    output: &wasapi::AudioClient,
    writer: &wasapi::AudioRenderClient,
) -> Res<()> {
    let mut limiter = Limiter::new(cap.channels, cap.rate);
    let mut makeup = 0.0f32;
    let mut queue: std::collections::VecDeque<u8> =
        std::collections::VecDeque::with_capacity(1920 * cap.byte_rate());
    let mut owned = std::collections::HashSet::<String>::new();
    let mut events = SessionEvents::new();
    let mut render = RenderGuard::new(output);
    let mut checked = Instant::now();
    let mut samples = Vec::<f32>::new();
    let mut packet = std::collections::VecDeque::<u8>::new();
    let mut block = Vec::<f32>::new();
    let settle_start = Instant::now();
    let mut quiet_since = Instant::now();
    let mut clean_since: Option<Instant> = None;
    // Wait for the hush to take effect. Pre-hush packets may still contain the
    // original signal and are never rendered.
    while pct.load(SeqCst) > 100 {
        if events.trip.swap(false, SeqCst) {
            pct.store(0, SeqCst);
            return Ok(());
        }
        if checked.elapsed() >= Duration::from_millis(150) {
            checked = Instant::now();
            if !watch_sessions(device, pid, saved, &mut owned, &mut events)? {
                pct.store(0, SeqCst);
                return Ok(());
            }
            if events.trip.swap(false, SeqCst) {
                pct.store(0, SeqCst);
                return Ok(());
            }
        }
        let _ = cap.event.wait_for_event(20);
        let mut any = false;
        let mut gate = true;
        while cap.capture.get_next_packet_size()?.unwrap_or(0) > 0 {
            if read_packet(cap, &mut packet, &mut samples)? {
                any = true;
                gate &= samples.iter().all(|&s| raw_gate_ok(s));
            }
        }
        if any {
            quiet_since = Instant::now();
            if gate {
                clean_since.get_or_insert_with(Instant::now);
            } else {
                clean_since = None;
            }
        }
        if clean_since.is_some_and(|t| t.elapsed() >= SETTLE_CLEAN)
            || (clean_since.is_none() && quiet_since.elapsed() >= SETTLE_QUIET)
        {
            break;
        }
        if settle_start.elapsed() >= SETTLE_MAX {
            if pct.load(SeqCst) > 100 {
                failed.store(true, SeqCst);
                pct.store(1, SeqCst);
            }
            return Ok(());
        }
    }
    if pct.load(SeqCst) <= 100 {
        return Ok(());
    }
    let mut last_poll = Instant::now();
    while pct.load(SeqCst) > 100 {
        if events.trip.swap(false, SeqCst) {
            pct.store(0, SeqCst);
            return Ok(());
        }
        if checked.elapsed() >= Duration::from_millis(100) {
            checked = Instant::now();
            if !watch_sessions(device, pid, saved, &mut owned, &mut events)? {
                pct.store(0, SeqCst);
                return Ok(());
            }
            if events.trip.swap(false, SeqCst) {
                pct.store(0, SeqCst);
                return Ok(());
            }
        }
        let _ = cap.event.wait_for_event(20);
        while cap.capture.get_next_packet_size()?.unwrap_or(0) > 0 {
            if !read_packet(cap, &mut packet, &mut samples)? {
                continue;
            }
            if !samples.iter().all(|&s| raw_gate_ok(s)) {
                failed.store(true, SeqCst);
                pct.store(1, SeqCst);
                return Ok(());
            }
            let p = pct.load(SeqCst);
            if p <= 100 {
                break;
            }
            let target = (p as f32 / 100.0).min(2.0) / HUSH_EFFECTIVE;
            let frames = samples.len() / cap.channels;
            let alpha = 1.0 - (-(frames as f32 / cap.rate) / MAKEUP_SMOOTH_S).exp();
            makeup += (target - makeup) * alpha;
            block.clear();
            for raw in &samples {
                block.push(makeup_sample(*raw, makeup));
            }
            // Hard post-makeup gate: if anything would exceed +12 dBFS,
            // silence the stream and stop instead of feeding the limiter.
            if !block.iter().all(|&s| post_gate_ok(s)) {
                failed.store(true, SeqCst);
                pct.store(1, SeqCst);
                return Ok(());
            }
            limiter.process(&mut block);
            let room = 1920usize.saturating_sub(queue.len() / cap.byte_rate());
            let n = frames.min(room);
            for frame in 0..n {
                for c in 0..cap.channels {
                    queue.extend(
                        block[frame * cap.channels + c]
                            .to_le_bytes()
                            .iter()
                            .copied(),
                    );
                }
            }
            if pct.load(SeqCst) <= 100 {
                break;
            }
            let space = output.get_available_space_in_frames()? as usize * cap.byte_rate();
            let bytes = queue.len().min(space);
            if bytes > 0 {
                render.ensure()?;
                let chunk = &mut queue.make_contiguous()[..bytes];
                writer.write_to_device(chunk, None)?;
                queue.drain(..bytes);
                last_poll = Instant::now();
            }
        }
        if render.active || queue.len() >= 480 * cap.byte_rate() {
            let space = output.get_available_space_in_frames()? as usize * cap.byte_rate();
            let bytes = queue.len().min(space);
            if bytes > 0 {
                render.ensure()?;
                let chunk = &mut queue.make_contiguous()[..bytes];
                writer.write_to_device(chunk, None)?;
                queue.drain(..bytes);
                last_poll = Instant::now();
            }
        }
        let _ = last_poll;
    }
    Ok(())
}
fn hush_boost(
    pid: u32,
    device: String,
    pct: Arc<AtomicU32>,
    failed: Arc<AtomicBool>,
    live: Arc<AtomicBool>,
    saved: Arc<Mutex<HashMap<String, f32>>>,
) -> Res<thread::JoinHandle<()>> {
    let (ready_tx, ready_rx) = mpsc::channel::<bool>();
    let handle = thread::spawn(move || {
        let Ok(_com) = Apartment::open() else {
            let _ = ready_tx.send(false);
            return;
        };
        let result = (|| -> Res<(
            HushCapture,
            wasapi::AudioClient,
            wasapi::AudioRenderClient,
        )> {
            let api = DeviceEnumerator::new()?;
            let d = api.get_device(&device)?;
            let cap = HushCapture::open(pid)?;
            let mut output = d.get_iaudioclient()?;
            output.initialize_client(
                &cap.format,
                Direction::Render,
                wasapi::StreamMode::PollingShared {
                    autoconvert: true,
                    buffer_duration_hns: 400_000,
                },
                None,
            )?;
            let writer = output.get_audiorenderclient()?;
            Ok((cap, output, writer))
        })();
        match result {
            Ok((cap, output, writer)) => {
                let guard = WorkerGuard::new(live.clone());
                if ready_tx.send(true).is_err() {
                    return;
                }
                let res = hush_transport(
                    pid,
                    &device,
                    &pct,
                    &failed,
                    &saved,
                    &cap,
                    &output,
                    &writer,
                );
                if res.is_err() && pct.load(SeqCst) > 100 {
                    failed.store(true, SeqCst);
                    pct.store(1, SeqCst);
                }
                drop(guard);
            }
            Err(_) => {
                let _ = ready_tx.send(false);
            }
        }
    });
    match ready_rx.recv_timeout(Duration::from_secs(3)) {
        Ok(true) => Ok(handle),
        _ => {
            let _ = handle.join();
            Err("hush".into())
        }
    }
}
struct Monitor {
    live: Arc<AtomicBool>,
    volume: Arc<AtomicU32>,
    peak: Arc<AtomicU32>,
    worker: thread::JoinHandle<()>,
}
impl Drop for Monitor {
    fn drop(&mut self) {
        self.live.store(false, SeqCst)
    }
}
impl Monitor {
    fn start(mic: String, output: String, level: u32, extra: f32) -> Self {
        let live = Arc::new(AtomicBool::new(true));
        let volume = Arc::new(AtomicU32::new(level));
        let peak = Arc::new(AtomicU32::new(0));
        let (active, gain, meter) = (live.clone(), volume.clone(), peak.clone());
        let worker = thread::spawn(move || {
            let _ = listen(
                &mic,
                &output,
                Source::Microphone(&active, &gain, &meter, sound::MicGain::new(extra)),
            );
        });
        Self {
            live,
            volume,
            peak,
            worker,
        }
    }
}
fn listen(mic: &str, output: &str, source: Source) -> Res<()> {
    let _com = Apartment::open()?;
    let api = DeviceEnumerator::new()?;
    let input = api.get_device(mic)?;
    let d = api.get_device(output)?;
    if input.get_direction() != Direction::Capture || d.get_direction() != Direction::Render {
        return Err("device".into());
    }
    relay(input.get_iaudioclient()?, &d, source)
}
enum Source<'a> {
    Microphone(&'a AtomicBool, &'a AtomicU32, &'a AtomicU32, sound::MicGain),
}
impl Source<'_> {
    fn running(&self) -> bool {
        match self {
            Self::Microphone(live, _, _, _) => live.load(SeqCst),
        }
    }
    fn mix(&self, chunk: &mut [u8]) {
        let (pct, meter, boost) = match self {
            Self::Microphone(_, n, peak, extra) => {
                (n.load(SeqCst).min(100) + 100, Some(peak), Some(extra))
            }
        };
        let gain = pct.saturating_sub(100).min(100) as f32 / 100.;
        let mut max = 0.0f32;
        for s in chunk.chunks_exact_mut(4) {
            let x = f32::from_le_bytes(s[..].try_into().unwrap());
            let x = boost.map_or(x, |b| b.sample(x));
            max = max.max(x.abs());
            let y = if x.is_finite() {
                (x * gain).clamp(-0.96, 0.96)
            } else {
                0.
            };
            s.copy_from_slice(&y.to_le_bytes());
        }
        if let Some(peak) = meter {
            peak.fetch_max(percent(max), SeqCst);
        }
    }
}
fn relay(mut input: wasapi::AudioClient, d: &Device, source: Source) -> Res<()> {
    use wasapi::{SampleType, StreamMode, WaveFormat};
    if !source.running() {
        return Ok(());
    }
    let fmt = WaveFormat::new(32, 32, SampleType::Float, 48000, 2, None);
    input.initialize_client(
        &fmt,
        Direction::Capture,
        StreamMode::EventsShared {
            autoconvert: true,
            buffer_duration_hns: 0,
        },
        None,
    )?;
    let event = input.set_get_eventhandle()?;
    let reader = input.get_audiocaptureclient()?;
    let mut output = d.get_iaudioclient()?;
    output.initialize_client(
        &fmt,
        Direction::Render,
        StreamMode::PollingShared {
            autoconvert: true,
            buffer_duration_hns: 400_000,
        },
        None,
    )?;
    let writer = output.get_audiorenderclient()?;
    let mut queue = std::collections::VecDeque::with_capacity(4800 * 8);
    let mut started = false;
    input.start_stream()?;
    while source.running() {
        let _ = event.wait_for_event(40);
        while reader.get_next_packet_size()?.unwrap_or(0) > 0 {
            let old = queue.len();
            reader.read_from_device_to_deque(&mut queue)?;
            if queue.len() == old {
                break;
            }
        }
        let drop_bytes = queue.len().saturating_sub(1920 * 8);
        queue.drain(..drop_bytes);
        let bytes = queue
            .len()
            .min(output.get_available_space_in_frames()? as usize * 8);
        if bytes == 0 {
            continue;
        }
        let chunk = &mut queue.make_contiguous()[..bytes];
        if !source.running() {
            break;
        }
        source.mix(chunk);
        writer.write_to_device(chunk, None)?;
        if !started {
            output.start_stream()?;
            started = true;
        }
        queue.drain(..bytes);
    }
    let _ = input.stop_stream();
    if started {
        let _ = output.stop_stream();
    }
    Ok(())
}
struct Engine {
    boosts: HashMap<u32, Boost>,
    out: String,
    saved: Arc<Mutex<HashMap<String, f32>>>,
}
impl Default for Engine {
    fn default() -> Self {
        let saved: HashMap<String, f32> = read("hush");
        let saved = saved
            .into_iter()
            .filter(|(_, v)| v.is_finite() && (0.0..=1.0).contains(v))
            .collect();
        Self {
            boosts: HashMap::new(),
            out: String::new(),
            saved: Arc::new(Mutex::new(saved)),
        }
    }
}
impl Drop for Engine {
    fn drop(&mut self) {
        self.shutdown();
    }
}
impl Engine {
    fn shutdown(&mut self) {
        if self.out.is_empty() {
            self.boosts.clear();
            return;
        }
        if let Ok(api) = DeviceEnumerator::new()
            && let Ok(device) = api.get_device(&self.out)
        {
            self.release_all(&device);
        }
        self.boosts.clear();
    }
    fn stop_owner(
        &mut self,
        device: &Device,
        procs: &HashMap<u32, (String, u32)>,
        owner: u32,
    ) {
        if let Some(boost) = self.boosts.remove(&owner) {
            drop(boost);
        }
        let _ = restore_tree(device, owner, procs, &self.saved);
    }
    fn stop_containing(
        &mut self,
        device: &Device,
        procs: &HashMap<u32, (String, u32)>,
        pid: u32,
    ) -> bool {
        let owner = self
            .boosts
            .keys()
            .copied()
            .find(|&o| o == pid || contains_process(procs, o, pid));
        if let Some(owner) = owner {
            self.stop_owner(device, procs, owner);
            true
        } else {
            false
        }
    }
    fn release_all(&mut self, device: &Device) {
        let procs = processes();
        let owners: Vec<u32> = self.boosts.keys().copied().collect();
        for owner in owners {
            self.stop_owner(device, &procs, owner);
        }
    }
    fn recover(
        &mut self,
        live: &[Session],
        procs: &HashMap<u32, (String, u32)>,
    ) -> Res<()> {
        let owners: Vec<u32> = self.boosts.keys().copied().collect();
        let mut guard = self.saved.lock().unwrap();
        let mut touched = false;
        for s in live {
            let in_boost = owners
                .iter()
                .any(|&o| o == s.pid || contains_process(procs, o, s.pid));
            if in_boost {
                continue;
            }
            let stable = unsafe { session_id(&s.info) };
            let instance = unsafe { session_instance_id(&s.info) };
            let volume = unsafe { s.volume.GetMasterVolume()? };
            if is_hush(volume) {
                let target = stable
                    .as_ref()
                    .and_then(|k| guard.get(k).copied())
                    .or_else(|| instance.as_ref().and_then(|k| guard.get(k).copied()))
                    .unwrap_or(1.0);
                let target = if target.is_finite() {
                    target.clamp(0., 1.)
                } else {
                    1.0
                };
                unsafe { s.volume.SetMasterVolume(target, std::ptr::null())? };
                touched = true;
            }
            for key in [stable, instance].into_iter().flatten() {
                if guard.remove(&key).is_some() {
                    touched = true;
                }
            }
        }
        if touched {
            persist_saved(&guard);
        }
        Ok(())
    }
    fn start_boost(
        &mut self,
        device: &Device,
        procs: &HashMap<u32, (String, u32)>,
        live: &[Session],
        pid: u32,
        n: u32,
    ) -> Res<()> {
        for s in live {
            if s.pid == pid || contains_process(procs, pid, s.pid) {
                snapshot_saved(&self.saved, s, 1.0);
                unsafe {
                    let volume = s.volume.GetMasterVolume()?;
                    if !is_hush(volume) {
                        s.volume.SetMasterVolume(HUSH, std::ptr::null())?;
                    }
                }
            }
        }
        let pct = Arc::new(AtomicU32::new(n.clamp(101, 200)));
        let failed = Arc::new(AtomicBool::new(false));
        let live_flag = Arc::new(AtomicBool::new(false));
        match hush_boost(
            pid,
            self.out.clone(),
            pct.clone(),
            failed.clone(),
            live_flag.clone(),
            self.saved.clone(),
        ) {
            Ok(worker) => {
                self.boosts.insert(
                    pid,
                    Boost {
                        pct,
                        failed,
                        live: live_flag,
                        worker: Some(worker),
                    },
                );
                Ok(())
            }
            Err(_) => {
                let _ = restore_tree(device, pid, procs, &self.saved);
                Err("boost".into())
            }
        }
    }
    fn refresh(&mut self, q: Request) -> Res<View> {
        let api = DeviceEnumerator::new()?;
        let dir = if q.mic {
            Direction::Capture
        } else {
            Direction::Render
        };
        let devices = api.get_device_collection(dir)?;
        let mut v = View::default();
        for i in 0..devices.get_nbr_devices()? {
            if let Ok(d) = devices.get_device_at_index(i)
                && let (Ok(id), Ok(name)) = (d.get_id(), d.get_friendlyname())
            {
                v.devices.push((id, name));
            }
        }
        let device = if q.id.is_empty() {
            api.get_default_device(dir)?
        } else {
            api.get_device(&q.id)?
        };
        if device.get_direction() != dir {
            return Err("device".into());
        }
        v.id = device.get_id()?;
        if q.mic {
            if let Ok(outputs) = api.get_device_collection(Direction::Render) {
                let def = api
                    .get_default_device(Direction::Render)
                    .and_then(|d| d.get_id())
                    .unwrap_or_default();
                for i in 0..outputs.get_nbr_devices().unwrap_or(0) {
                    if let Ok(out) = outputs.get_device_at_index(i)
                        && let (Ok(id), Ok(name)) = (out.get_id(), out.get_friendlyname())
                    {
                        v.outputs.push((id, name));
                    }
                }
                v.outputs.sort_by_key(|(id, _)| *id != def);
            }
            let volume: IAudioEndpointVolume =
                unsafe { device.as_immdevice().Activate(CLSCTX_ALL, None)? };
            unsafe {
                match q.action {
                    Change::Volume(_, n) => volume
                        .SetMasterVolumeLevelScalar(n.min(100) as f32 / 100., std::ptr::null())?,
                    Change::Mute(_, m) => volume.SetMute(m, std::ptr::null())?,
                    _ => {}
                }
                v.input = input_range(&volume);
                if let Some((level, mut range)) = mic_boost(&device) {
                    if let Change::Boost(plan) = q.action {
                        // Reject stale previews rather than applying a different gain.
                        if plan.before != range || plan.input != v.input {
                            return Err("mic_changed".into());
                        }
                        plan.write(|set| {
                            match set {
                                SetGain::Hardware(db) => level.SetLevelUniform(db, None)?,
                                SetGain::Windows(db) => {
                                    volume.SetMasterVolumeLevel(db, std::ptr::null())?
                                }
                            }
                            Ok(())
                        })?;
                        range.db = level.GetLevel(0)?;
                        v.input = input_range(&volume);
                        v.applied = Some((plan.base, plan.extra));
                    }
                    v.boost = Some(range);
                } else if let Change::Boost(plan) = q.action {
                    if plan.before != SOFTWARE_ONLY {
                        return Err("mic_changed".into());
                    }
                    v.applied = Some((plan.base, plan.extra));
                }
                v.rows.push(Row {
                    level: percent(volume.GetMasterVolumeLevelScalar()?),
                    muted: volume.GetMute()?.as_bool(),
                    ..Default::default()
                });
            }
            return Ok(v);
        }
        if self.out != v.id {
            if !self.out.is_empty()
                && let Ok(old) = api.get_device(&self.out)
            {
                self.release_all(&old);
            }
            self.boosts.clear();
            self.out = v.id.clone();
        }
        let map = processes();
        let live = sessions(&device)?;
        self.recover(&live, &map)?;
        let mut failed = false;
        let dead: Vec<(u32, bool)> = self
            .boosts
            .iter()
            .filter_map(|(pid, b)| {
                let pct = b.pct.load(SeqCst);
                let stopped = pct == 0;
                let crashed = pct != 0 && !b.live.load(SeqCst);
                (stopped || crashed).then_some((*pid, b.failed.load(SeqCst) || crashed))
            })
            .collect();
        for (pid, bad) in dead {
            failed |= bad;
            self.stop_owner(&device, &map, pid);
        }
        for s in &live {
            let pid = s.pid;
            let name = map
                .get(&pid)
                .map(|p| p.0.clone())
                .unwrap_or_else(|| format!("PID {pid}"));
            let active = unsafe { s.info.GetState()? == AudioSessionStateActive };
            let can_boost = pid != 0
                && map.contains_key(&pid)
                && map.contains_key(&std::process::id())
                && !contains_process(&map, pid, std::process::id());
            unsafe {
                match q.action {
                    Change::Volume(p, n) if p == pid => {
                        if n > 100 {
                            if self.boosts.contains_key(&pid) {
                                if let Some(b) = self.boosts.get(&pid) {
                                    b.pct.store(n.clamp(101, 200), SeqCst);
                                }
                            } else if self.boosts.keys().any(|other| {
                                contains_process(&map, *other, pid)
                                    || contains_process(&map, pid, *other)
                            }) {
                                return Err("overlap".into());
                            } else {
                                if !can_boost
                                    || !active
                                    || s.volume.GetMute()?.as_bool()
                                {
                                    return Err("boost".into());
                                }
                                self.start_boost(&device, &map, &live, pid, n)?;
                            }
                        } else {
                            self.stop_containing(&device, &map, pid);
                            s.volume.SetMasterVolume(
                                n.min(100) as f32 / 100.,
                                std::ptr::null(),
                            )?;
                        }
                    }
                    Change::Mute(p, m) if p == pid => {
                        if m {
                            self.stop_containing(&device, &map, pid);
                        }
                        s.volume.SetMute(m, std::ptr::null())?;
                    }
                    _ => {}
                }
                let level = percent(s.volume.GetMasterVolume()?);
                let muted = s.volume.GetMute()?.as_bool();
                if let Some(row) = v.rows.iter_mut().find(|r| r.pid == pid) {
                    row.active |= active;
                    row.muted |= muted;
                    row.level = row.level.min(level);
                } else {
                    v.rows.push(Row {
                        pid,
                        name,
                        level,
                        muted,
                        active,
                        boostable: can_boost,
                    });
                }
            }
        }
        for r in &mut v.rows {
            r.boostable &= r.active && !r.muted;
            if let Some(b) = self.boosts.get(&r.pid) {
                r.level = b.pct.load(SeqCst).max(100);
            } else if self
                .boosts
                .keys()
                .any(|owner| contains_process(&map, *owner, r.pid))
            {
                // This session is hushed and captured through an ancestor's tree.
                r.level = 100;
            }
        }
        v.rows.sort_by(|a, b| {
            a.name
                .to_lowercase()
                .cmp(&b.name.to_lowercase())
                .then(a.pid.cmp(&b.pid))
        });
        if failed {
            return Err("boost".into());
        }
        Ok(v)
    }
}
fn percent(n: f32) -> u32 {
    (n.clamp(0., 1.) * 100.).round() as u32
}

// Remember the untrimmed Windows input only while both controls still
// match their readback. A manual volume change establishes a new baseline.
#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq)]
pub struct Trim {
    base: f32,
    hardware: f32,
    input: f32,
}
impl Trim {
    fn matches(self, boost: Range, input: Range) -> bool {
        self.hardware == boost.db
            && self.input == input.db
            && (input.db..=input.max).contains(&self.base)
            && self.base - input.db <= boost.step + 0.001
            && boost.db + input.db - self.base >= boost.min - 0.001
    }
}

#[derive(Clone, Copy, Debug)]
struct Plan {
    before: Range,
    input: Option<Range>,
    base: f32,
    hardware: f32,
    windows: f32,
    extra: f32,
    previous_extra: f32,
}
#[derive(Clone, Copy, Debug, PartialEq)]
enum SetGain {
    Hardware(f32),
    Windows(f32),
}
impl Plan {
    fn current(boost: Range, input: Option<Range>, trim: Option<Trim>) -> Self {
        let windows = input.map_or(0., |i| i.db);
        let base = match (input, trim) {
            (Some(i), Some(t)) if t.matches(boost, i) => t.base,
            _ => windows,
        };
        Self {
            before: boost,
            input,
            base,
            hardware: boost.db,
            windows,
            extra: 0.,
            previous_extra: 0.,
        }
    }
    fn with_extra(mut self, extra: f32) -> Self {
        self.extra = if extra.is_finite() {
            extra.clamp(0., MAX_DB)
        } else {
            0.
        };
        self.previous_extra = self.extra;
        self
    }
    fn total(self) -> f32 {
        self.gain() + self.extra
    }
    fn requested(self, db: f32) -> Option<Self> {
        if !(self.before.min..=MAX_DB).contains(&db) {
            return None;
        }
        let mut p = self.target(db.min(self.before.max))?;
        // QUANT adds what Windows cannot reach, so the total matches the request.
        p.extra = if db > self.before.max {
            db - p.gain()
        } else {
            0.
        };
        Some(p)
    }
    fn gain(self) -> f32 {
        self.hardware + (self.windows - self.base)
    }
    fn target(self, want: f32) -> Option<Self> {
        let b = self.before;
        if !(b.min..=b.max).contains(&want) {
            return None;
        }
        let steps = (want - b.min) / b.step;
        let mut best = Self {
            hardware: (b.min + steps.round() * b.step).clamp(b.min, b.max),
            windows: self.base,
            ..self
        };
        // Fine adjustment uses at most one boost interval of attenuation.
        // Avoid driving the preamp to its maximum for a small requested boost.
        if let Some(input) = self.input {
            let hardware = (b.min + steps.ceil() * b.step).min(b.max);
            let db = (self.base + want - hardware).clamp(input.min, self.base);
            let windows = (input.min + ((db - input.min) / input.step).round() * input.step)
                .clamp(input.min, self.base);
            let fine = Self {
                hardware,
                windows,
                ..self
            };
            if self.base - windows <= b.step + 0.001
                && fine.gain() >= b.min
                && (fine.gain() - want).abs() + 0.0001 < (best.gain() - want).abs()
            {
                best = fine;
            }
        }
        Some(best)
    }
    fn changed(self) -> bool {
        self.extra != self.previous_extra
            || (self.hardware - self.before.db).abs() > 0.0001
            || self
                .input
                .is_some_and(|i| (self.windows - i.db).abs() > 0.0001)
    }
    fn write(self, mut apply: impl FnMut(SetGain) -> Res<()>) -> Res<()> {
        let old = self.input.map_or(0., |r| r.db);
        let hardware = (
            SetGain::Hardware(self.hardware),
            SetGain::Hardware(self.before.db),
        );
        let input = (SetGain::Windows(self.windows), SetGain::Windows(old));
        let mut undo = None;
        // Do the cut first to avoid a loud transient between the two writes.
        for (next, prior) in if self.windows < old {
            [input, hardware]
        } else {
            [hardware, input]
        } {
            if next == prior {
                continue;
            }
            if let Err(e) = apply(next) {
                if let Some(restore) = undo {
                    apply(restore)?;
                }
                return Err(e);
            }
            undo = Some(prior);
        }
        Ok(())
    }
}

struct Playback {
    tab: usize,
    output: String,
    volume: u32,
    monitor: Option<Monitor>,
    error: bool,
    peak: f32,
    warned: bool,
}
impl Default for Playback {
    fn default() -> Self {
        Self {
            tab: 0,
            output: String::new(),
            volume: 20,
            monitor: None,
            error: false,
            peak: 0.,
            warned: false,
        }
    }
}
#[derive(Default)]
pub struct Panel {
    playback: Playback,
    draft: Option<String>,
    applying: bool,
    tx: Option<mpsc::Sender<Request>>,
    rx: Option<mpsc::Receiver<(bool, std::result::Result<View, String>)>>,
    worker: Option<thread::JoinHandle<()>>,
    views: [View; 2],
    last: [Option<Instant>; 2],
    pending: [bool; 2],
    errors: [String; 2],
    only_active: bool,
    /// The app mixer shows the lines between apps and outputs.
    pub lines: bool,
}
impl Drop for Panel {
    fn drop(&mut self) {
        self.shutdown();
    }
}
impl Panel {
    pub fn tab(&self) -> usize {
        self.playback.tab
    }
    pub fn stop_listening(&mut self) {
        self.playback = Playback::default();
        self.draft = None;
    }
    pub fn shutdown(&mut self) {
        if let Some(tx) = self.tx.take() {
            let _ = tx.send(Request {
                mic: false,
                id: String::new(),
                action: Change::Stop,
            });
        }
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
        self.rx = None;
    }
    fn send(&mut self, mic: bool, id: String, action: Change) {
        if self.tx.is_none() {
            let (tx, rx) = mpsc::channel::<Request>();
            let (result, read) = mpsc::channel();
            self.tx = Some(tx);
            self.rx = Some(read);
            self.worker = Some(thread::spawn(move || {
                let com = Apartment::open();
                let mut engine = Engine::default();
                while let Ok(q) = rx.recv() {
                    if matches!(q.action, Change::Stop) {
                        break;
                    }
                    let mic = q.mic;
                    let data = if com.is_ok() {
                        engine.refresh(q).map_err(|e| e.to_string())
                    } else {
                        Err("COM".into())
                    };
                    if result.send((mic, data)).is_err() {
                        break;
                    }
                }
            }));
        }
        let i = mic as usize;
        if !matches!(action, Change::Read) {
            self.errors[i].clear();
        }
        self.last[i] = Some(Instant::now());
        self.pending[i] = self
            .tx
            .as_ref()
            .unwrap()
            .send(Request { mic, id, action })
            .is_ok();
    }
    pub fn receive(
        &mut self,
        trims: &mut HashMap<String, Trim>,
        extra: &mut HashMap<String, f32>,
        hub: &capture::Hub,
    ) {
        if let Some(rx) = &self.rx {
            while let Ok((m, res)) = rx.try_recv() {
                let i = m as usize;
                self.pending[i] = false;
                match res {
                    Ok(v) => {
                        if m {
                            if v.id != self.views[i].id {
                                self.draft = None;
                            }
                            if let Some((base, db)) = v.applied {
                                if db > 0. {
                                    extra.insert(v.id.clone(), db);
                                } else {
                                    extra.remove(&v.id);
                                }
                                hub.set_mic_extra(extra);
                                self.applying = false;
                                self.draft = None;
                                if let (Some(b), Some(input)) = (v.boost, v.input) {
                                    trims.insert(
                                        v.id.clone(),
                                        Trim {
                                            base,
                                            hardware: b.db,
                                            input: input.db,
                                        },
                                    );
                                }
                            }
                            if !matches!((v.boost,v.input,trims.get(&v.id)),(Some(b),Some(i),Some(t)) if t.base>i.db && t.matches(b,i))
                            {
                                trims.remove(&v.id);
                            }
                        }
                        self.views[i] = v
                    }
                    Err(e) => {
                        if m {
                            self.playback.monitor = None;
                            self.applying = false;
                        }
                        if e != "boost" && e != "overlap" {
                            self.views[i] = View::default();
                        } else {
                            self.last[i] = None;
                        }
                        self.errors[i] = e;
                    }
                }
            }
        }
    }
    fn read(&mut self, mic: bool) {
        let i = mic as usize;
        if !self.pending[i] && self.last[i].is_none_or(|t| t.elapsed() > Duration::from_millis(800))
        {
            self.send(mic, self.views[i].id.clone(), Change::Read);
        }
    }
}

enum Scale {
    Windows,
    Boost(bool),
    Listen,
}
fn volume_row(
    ui: &mut Ui,
    key: impl std::hash::Hash,
    title: &str,
    level: &mut u32,
    scale: Scale,
    mute: Option<bool>,
    en: bool,
) -> (bool, bool) {
    let extent = if matches!(scale, Scale::Boost(_)) {
        200
    } else {
        100
    };
    let limit = if matches!(scale, Scale::Boost(true)) {
        200
    } else {
        100
    };
    let small = controls::compact(ui);
    let id = ui.id().with(key);
    let original = *level;
    let row = ui
        .allocate_space(vec2(ui.available_width(), if small { 56. } else { 68. }))
        .1;
    let h = if small { 27. } else { 34. };
    let right = row.right();
    let w = if small { 68. } else { 84. };
    let field = Rect::from_min_size(pos2(right - w, row.top()), vec2(w, h));
    let has_mute = mute.is_some();
    let gap = if matches!(scale, Scale::Windows) {
        if small { 22. } else { 32. }
    } else {
        6.
    };
    let button = field.translate(vec2(-w - gap, 0.));
    let end = if has_mute {
        button.left()
    } else {
        field.left()
    };
    let galley = controls::single_line(
        ui,
        title,
        font(if small { 13. } else { 15. }, true),
        TEXT,
        end - row.left() - 8.,
    );
    if galley.elided {
        tooltip(
            &ui.interact(row.with_max_x(end - 5.), id.with("title"), Sense::hover()),
            title,
        );
    }
    ui.painter().galley(
        pos2(row.left(), field.center().y - galley.size().y * 0.5),
        galley,
        TEXT,
    );
    let toggle = mute.is_some_and(|m| {
        controls::choice(
            ui,
            button,
            if m {
                tr(en, "Zapnout", "Unmute")
            } else {
                tr(en, "Ztlumit", "Mute")
            },
            m,
        )
        .clicked()
    });
    place(
        ui,
        field,
        DragValue::new(level)
            .range(0..=limit)
            .suffix(" %")
            .update_while_editing(false),
    );
    let track = row.with_min_y(field.bottom() + 1.);
    let resp = ui
        .interact(track, id.with("bar"), Sense::click_and_drag())
        .on_hover_cursor(CursorIcon::PointingHand);
    let rail = track.shrink2(vec2(7., 0.));
    if let Some(p) = resp.interact_pointer_pos() {
        *level = ((p.x - rail.left()) / rail.width() * extent as f32)
            .round()
            .clamp(0., limit as f32) as u32;
    }
    if resp.double_clicked() {
        *level = if matches!(scale, Scale::Listen) {
            20
        } else {
            100
        };
    }
    if resp.has_focus() {
        let delta = ui.input(|i| {
            i.num_presses(Key::ArrowRight) as i32 - i.num_presses(Key::ArrowLeft) as i32
        });
        *level = (*level as i32 + delta).clamp(0, limit as i32) as u32;
    }
    let at = |n: u32| rail.left() + rail.width() * n as f32 / extent as f32;
    let draw = |a, b, color| {
        ui.painter().rect_filled(
            Rect::from_min_max(
                pos2(at(a), rail.center().y - 2.5),
                pos2(at(b), rail.center().y + 2.5),
            ),
            3,
            color,
        )
    };
    draw(0, 100, Color32::from_rgb(55, 56, 65));
    if extent > 100 {
        draw(
            100,
            extent,
            if limit > 100 {
                Color32::from_rgb(78, 56, 32)
            } else {
                Color32::from_rgb(35, 35, 41)
            },
        );
        if limit == 100 {
            tooltip(
                &resp,
                tr(
                    en,
                    "Zesílení je dostupné pro aktivní neztlumené aplikace.",
                    "Boost is available for active, unmuted applications.",
                ),
            );
        }
    }
    draw(
        0,
        (*level).min(100),
        if mute == Some(true) { MUTED } else { green() },
    );
    if *level > 100 {
        draw(100, *level, GOLD);
    }
    if extent > 100 {
        ui.painter().vline(
            at(100),
            rail.center().y - 8. ..=rail.center().y + 8.,
            Stroke::new(1.75_f32, TEXT),
        );
    }
    ui.painter().circle_filled(
        pos2(at(*level), rail.center().y),
        6.,
        if *level > 100 { GOLD } else { TEXT },
    );
    (*level != original, toggle)
}
impl App {
    pub fn audio_ui(&mut self, ui: &mut Ui, mic: bool) {
        let en = self.p.en;
        let t = |a, b| tr(en, a, b);
        let p = &mut self.mixer;
        if !mic {
            let mut tab = usize::from(p.lines);
            controls::tabs(ui, "mixer-mode", &mut tab, &[t("Hlasitost", "Levels"), t("Linky", "Lines")]);
            ui.add_space(if controls::compact(ui) { 7. } else { 10. });
            p.lines = tab == 1;
            if p.lines {
                return router::ui(ui, en, &self.a, &mut self.p.lines);
            }
        }
        let i = mic as usize;
        if self.a.hwnd != 0 {
            p.read(mic);
            ui.ctx()
                .request_repaint_after(Duration::from_millis(if p.pending[i] { 60 } else { 410 }));
        }
        if !p.errors[i].is_empty() {
            let msg = match p.errors[i].as_str() {
                "mic_changed" => t(
                    "Nastavení mikrofonu se změnilo. Zkontroluj hodnotu a potvrď ji znovu.",
                    "Microphone settings changed. Check the value and reapply.",
                ),
                "boost" => t(
                    "Zesílení aplikace selhalo. Zůstává hlasitost Windows.",
                    "App boost unavailable. Windows volume remains active.",
                ),
                "overlap" => t(
                    "Nadřazený nebo podřízený proces už má zesílení.",
                    "A parent or child process is already boosted.",
                ),
                _ => t(
                    "Zvukové zařízení se nepodařilo nastavit.",
                    "Could not access the audio device.",
                ),
            };
            ui.colored_label(RED, msg).on_hover_text(&p.errors[i]);
            if ui.button(t("Obnovit", "Refresh")).clicked() {
                p.errors[i].clear();
                p.last[i] = None;
            }
        }
        let v = &mut p.views[i];
        if v.devices.is_empty() {
            ui.label(t("Načítám zvuková zařízení…", "Loading audio devices…"));
            return;
        }
        let mut selected = v.id.clone();
        let area = ui
            .allocate_space(vec2(
                ui.available_width(),
                if controls::compact(ui) { 32. } else { 40. },
            ))
            .1;
        controls::combo(
            ui,
            area,
            "device",
            if mic {
                t("Mikrofon", "Microphone")
            } else {
                t("Výstup", "Output")
            },
            &mut selected,
            &v.devices,
        );
        if selected != v.id {
            p.errors[i].clear();
            if mic {
                p.playback.monitor = None;
                p.draft = None;
            }
            p.send(mic, selected, Change::Read);
            return;
        }
        let mut action = None;
        if mic {
            let playback = &mut p.playback;
            controls::tabs(
                ui,
                "mic-mode",
                &mut playback.tab,
                &[t("Hlasitost", "Levels"), t("Odposlech", "Listen")],
            );
            ui.add_space(if controls::compact(ui) { 7. } else { 10. });
            let extra = self.p.mic_extra.get(&v.id).copied().unwrap_or_default();
            playback.ui(ui, v, en, self.a.hwnd != 0, extra);
            if playback.tab == 1 {
                return;
            }
            if let Some(r) = v.rows.first_mut() {
                let (changed, mute) = volume_row(
                    ui,
                    "input",
                    t("Vstup Windows", "Windows input"),
                    &mut r.level,
                    Scale::Windows,
                    Some(r.muted),
                    en,
                );
                if changed {
                    action = Some(Change::Volume(0, r.level));
                }
                if mute {
                    playback.monitor = None;
                    action = Some(Change::Mute(0, !r.muted));
                }
            }
            let current = Plan::current(
                v.boost.unwrap_or(SOFTWARE_ONLY),
                v.input,
                self.p.mic_trim.get(&v.id).copied(),
            )
            .with_extra(extra);
            if let Some(plan) = boost_ui(ui, en, current, &mut p.draft, p.applying) {
                if plan.extra != extra {
                    playback.monitor = None;
                    if plan.extra > 0. {
                        playback.volume = playback.volume.min(5);
                    }
                }
                action = Some(Change::Boost(plan));
            }
            ui.add_space(3.);
            let mut gain = self.p.record.mic_volume as u32;
            if volume_row(
                ui,
                "record-gain",
                t("Jen záznamy QUANT", "QUANT recordings only"),
                &mut gain,
                Scale::Boost(true),
                None,
                en,
            )
            .0
            {
                self.a.hub.mic_gain(gain as u16);
                self.p.record.mic_volume = gain as u16;
                self.record.draft.mic_volume = gain as u16;
            }
            controls::hint(
                ui,
                t(
                    "Dolní posuvník platí pro mikrofon vybraný v Nahrávání → Zvuk. Nezapíná snímání. Dvojklik vrátí 100 %.",
                    "The last slider affects the mic in Recording → Audio. It does not enable recording. Double-click for 100%.",
                ),
            );
        } else {
            ui.horizontal(|ui| {
                ui.spacing_mut().item_spacing.x = 18.;
                ui.colored_label(green(), "Windows  0–100 %");
                ui.colored_label(GOLD, t("Zesílení  101–200 %", "Boost  101–200 %"));
            });
            controls::switch(
                ui,
                &mut p.only_active,
                t("Jen aktivní aplikace", "Only active apps"),
            );
            let mut shown = 0;
            for r in &mut v.rows {
                if p.only_active && !r.active {
                    continue;
                }
                shown += 1;
                let name = if r.pid == 0 {
                    t("Systémové zvuky", "System sounds").to_owned()
                } else {
                    format!("{}  ·  {}", r.name, r.pid)
                };
                ui.push_id(r.pid, |ui| {
                    let (changed, mute) = volume_row(
                        ui,
                        "volume",
                        &name,
                        &mut r.level,
                        Scale::Boost(r.boostable),
                        Some(r.muted),
                        en,
                    );
                    if changed {
                        action = Some(Change::Volume(r.pid, r.level));
                    }
                    if mute {
                        action = Some(Change::Mute(r.pid, !r.muted));
                    }
                });
            }
            if shown == 0 {
                ui.label(t(
                    "Spusť v aplikaci zvuk nebo vyber jiný výstup.",
                    "Play audio in an app or select another output.",
                ));
            }
            controls::hint(
                ui,
                t(
                    "Bílá čárka značí 100 %. Dvojklik vrátí 100 %. Nad limit QUANT převezme zvuk aktivního procesu a jeho podprocesů, zesílí ho a ohlídá. Ztlumení, změna výstupu nebo ruční zásah hlasitosti zesílení vypne.",
                    "The white mark is 100%. Double-click to reset. Above it QUANT takes over the active process tree's audio, amplifies it and keeps it limited. Muting, switching outputs or changing the volume stops the boost.",
                ),
            );
        }
        if let Some(change) = action
            && self.a.hwnd != 0
        {
            if matches!(change, Change::Boost(_)) {
                p.applying = true;
            }
            p.send(mic, selected, change);
        }
    }
}

#[test]
fn hush_gate_and_makeup() {
    assert!(raw_gate_ok(1e-6));
    assert!(raw_gate_ok(-HUSH_GATE));
    assert!(!raw_gate_ok(HUSH_GATE * 1.01));
    assert!(!raw_gate_ok(f32::INFINITY));
    assert!(!raw_gate_ok(f32::NAN));
    assert_eq!(makeup_sample(1e-6, 1e6), 1.0);
    assert_eq!(makeup_sample(0.5, 1e6), 0.0);
    assert_eq!(makeup_sample(-1e-6, f32::NAN), 0.0);
    assert_eq!(makeup_sample(-1e-6, 2.0), -2e-6);
    assert_eq!(percent(0.42), 42);
}
#[test]
fn post_gate_and_volume_event() {
    assert!(post_gate_ok(POST_GATE));
    assert!(!post_gate_ok(POST_GATE + 0.01));
    assert!(!post_gate_ok(f32::INFINITY));
    assert!(!post_gate_ok(f32::NAN));
    let trip = Arc::new(AtomicBool::new(false));
    let events: IAudioSessionEvents = HushEvents { trip: trip.clone() }.into();
    unsafe {
        events
            .OnSimpleVolumeChanged(HUSH, false, std::ptr::null())
            .unwrap();
    }
    assert!(!trip.load(SeqCst));
    unsafe {
        events
            .OnSimpleVolumeChanged(1.0, false, std::ptr::null())
            .unwrap();
    }
    assert!(trip.load(SeqCst));
    trip.store(false, SeqCst);
    unsafe {
        events
            .OnSimpleVolumeChanged(HUSH, true, std::ptr::null())
            .unwrap();
    }
    assert!(trip.load(SeqCst));
}
#[test]
fn limiter_holds_ceiling_and_releases() {
    let mut limiter = Limiter::new(2, 48_000.);
    let frames = 4_800;
    let mut block = vec![2.0f32; frames * 2];
    limiter.process(&mut block);
    let lookahead = limiter.lookahead;
    assert!(block[..lookahead * 2].iter().all(|&s| s == 0.0));
    assert!(block.iter().all(|&s| s.abs() <= CEILING + 1e-6));
    assert!((block[frames * 2 - 1].abs() - CEILING).abs() < 1e-4);
    let mut soft = vec![0.5f32; frames * 2];
    limiter.process(&mut soft);
    let tail = soft[frames * 2 - 1];
    assert!(tail > 0.34 && tail <= 0.5 + 1e-6);
}

#[cfg(test)]
impl Panel {
    pub fn high_example(&mut self) {
        self.draft = Some("999999".into());
    }
    pub fn draft_example(&mut self) {
        self.draft = Some("15".into());
    }
    pub fn listen_tab(&mut self, active: bool) {
        self.playback.tab = 1;
        if active {
            let live = Arc::new(AtomicBool::new(true));
            let on = live.clone();
            let worker = thread::spawn(move || {
                while on.load(SeqCst) {
                    thread::sleep(Duration::from_millis(10));
                }
            });
            self.playback.output = "out".into();
            self.playback.monitor = Some(Monitor {
                live,
                volume: Arc::new(AtomicU32::new(20)),
                peak: Arc::new(AtomicU32::new(84)),
                worker,
            });
        }
    }
    pub fn demo() -> Self {
        let mut p = Panel::default();
        for (i, v) in p.views.iter_mut().enumerate() {
            v.id = "default".into();
            v.devices.push((
                v.id.clone(),
                if i == 0 {
                    "Speakers (High Definition Audio Device)"
                } else {
                    "Microphone (High Definition Audio Device)"
                }
                .into(),
            ));
            if i == 0 {
                v.rows.push(Row {
                    pid: 1284,
                    name: "Spotify".into(),
                    level: 145,
                    active: true,
                    boostable: true,
                    ..Default::default()
                });
                v.rows.push(Row {
                    pid: 8132,
                    name: "Discord".into(),
                    level: 80,
                    active: true,
                    boostable: true,
                    ..Default::default()
                });
                v.rows.push(Row {
                    pid: 9420,
                    name: "Chrome".into(),
                    level: 90,
                    muted: true,
                    ..Default::default()
                });
            } else {
                v.outputs.push((
                    "out".into(),
                    "Headphones (High Definition Audio Device)".into(),
                ));
                v.input = Some(Range {
                    min: -34.5,
                    max: 12.,
                    step: 1.5,
                    db: 12.,
                });
                v.boost = Some(Range {
                    min: 0.,
                    max: 30.,
                    step: 10.,
                    db: 10.,
                });
                v.rows.push(Row {
                    level: 100,
                    ..Default::default()
                });
            }
        }
        p
    }
}

impl Playback {
    fn ui(&mut self, ui: &mut Ui, v: &View, en: bool, real: bool, extra: f32) {
        let t = |a, b| tr(en, a, b);
        let small = controls::compact(ui);
        if self
            .monitor
            .as_ref()
            .is_some_and(|m| m.worker.is_finished())
        {
            self.monitor = None;
            self.error = true;
        }
        if !v.outputs.iter().any(|(id, _)| id == &self.output) {
            self.monitor = None;
            self.output = v
                .outputs
                .first()
                .map(|(id, _)| id.clone())
                .unwrap_or_default();
        }
        if self.tab == 0 && self.monitor.is_none() {
            return;
        }
        if self.output.is_empty() {
            ui.colored_label(
                RED,
                t(
                    "Připoj sluchátka nebo reproduktory.",
                    "Connect headphones or speakers.",
                ),
            );
            return;
        }
        let h = if small { 32. } else { 40. };
        let muted = v.rows.first().is_none_or(|r| r.muted);
        if muted {
            self.monitor = None;
        }
        if self.tab == 1 {
            if extra > 0. {
                if self.monitor.is_none() && !self.warned {
                    self.volume = self.volume.min(5);
                    self.warned = true;
                }
                ui.colored_label(
                    GOLD,
                    format!(
                        "QUANT +{} dB  ·  {}",
                        db_text(extra),
                        t("Začni potichu", "Start at low volume")
                    ),
                );
            }
            let old = self.output.clone();
            let area = ui.allocate_space(vec2(ui.available_width(), h)).1;
            controls::combo(
                ui,
                area,
                "listen-device",
                t("Přehrát do", "Listen on"),
                &mut self.output,
                &v.outputs,
            );
            if self.output != old {
                self.monitor = None;
                self.error = false;
            }
            volume_row(
                ui,
                "listen-volume",
                t("Hlasitost odposlechu", "Listening volume"),
                &mut self.volume,
                Scale::Listen,
                None,
                en,
            );
        } else if self.monitor.is_none() {
            return;
        }
        let listening = self.monitor.is_some();
        let label = if listening {
            t("Vypnout odposlech", "Stop listening")
        } else {
            t("Poslechnout se", "Listen to myself")
        };
        let area = ui.allocate_space(vec2(ui.available_width(), h)).1;
        let button = if listening {
            area.with_min_x(area.right() - if small { 148. } else { 180. })
        } else {
            area
        };
        let click = ui
            .add_enabled_ui(!muted, |ui| {
                controls::button(ui, button, label, true, !listening).clicked()
            })
            .inner;
        if click && real {
            self.error = false;
            if listening {
                self.monitor = None;
            } else {
                self.monitor = Some(Monitor::start(
                    v.id.clone(),
                    self.output.clone(),
                    self.volume,
                    extra,
                ));
            }
        }
        if let Some(m) = &self.monitor {
            m.volume.store(self.volume, SeqCst);
            ui.ctx().request_repaint_after(Duration::from_millis(40));
            let peak = m.peak.swap(0, SeqCst) as f32 / 100.;
            self.peak = peak.max(self.peak * 0.86);
            let meter = area
                .with_max_x(button.left() - 12.)
                .shrink2(vec2(0., (h - 16.) * 0.5));
            if meter.width() < 80. {
                return;
            }
            let size = meter.width() / 36.;
            for i in 0..36 {
                let rect = Rect::from_min_size(
                    meter.min + vec2(size * i as f32, 2.),
                    vec2(size - 2., 12.),
                );
                let ink = if i as f32 >= 36. * self.peak {
                    layout::LINE
                } else if i > 33 {
                    RED
                } else if i > 28 {
                    GOLD
                } else {
                    green()
                };
                ui.painter().rect_filled(rect, 2, ink);
            }
        } else {
            self.peak = 0.;
            if muted {
                ui.colored_label(
                    GOLD,
                    t(
                        "Nejdřív zapni mikrofon na kartě Hlasitost.",
                        "Unmute the microphone in Levels first.",
                    ),
                );
            }
            if self.error {
                ui.colored_label(
                    RED,
                    t(
                        "Odposlech se nezdařil. Zkontroluj zařízení a přístup k mikrofonu.",
                        "Check your devices and microphone permissions.",
                    ),
                );
            }
        }
        if self.tab == 1 {
            controls::hint(
                ui,
                t(
                    "Použij sluchátka. Zvuk můžeš ladit i na kartě Hlasitost. Při záznamu zvuku PC bude hlas i v klipu.",
                    "Use headphones. Adjust gain in Levels while listening. PC audio recordings may include your voice.",
                ),
            );
        }
    }
}

#[test]
fn monitor_volume_and_stop() {
    let live = AtomicBool::new(true);
    let volume = AtomicU32::new(20);
    let meter = AtomicU32::new(0);
    let source = Source::Microphone(&live, &volume, &meter, sound::MicGain::new(0.));
    let mut chunk = [0.5f32, -0.75, 0.0, 0.1].map(f32::to_le_bytes).concat();
    source.mix(&mut chunk);
    assert_eq!(meter.load(SeqCst), 75);
    assert_eq!(f32::from_le_bytes(chunk[..4].try_into().unwrap()), 0.1);
    volume.store(0, SeqCst);
    source.mix(&mut chunk);
    assert!(
        chunk
            .chunks_exact(4)
            .all(|s| f32::from_le_bytes(s.try_into().unwrap()) == 0.)
    );
    assert!(source.running());
    live.store(false, SeqCst);
    assert!(!source.running());
}

#[test]
#[ignore = "Uses a silent test process and the Windows audio engine, no microphone"]
fn silent_process_loopback() -> Res<()> {
    use wasapi::{AudioClient, SampleType, StreamMode, WaveFormat};
    let _com = Apartment::open()?;
    let api = DeviceEnumerator::new()?;
    let d = api.get_default_device(Direction::Render)?;
    let fmt = WaveFormat::new(32, 32, SampleType::Float, 48000, 2, None);
    let mut input = AudioClient::new_application_loopback_client(std::process::id(), true)?;
    input.initialize_client(
        &fmt,
        Direction::Capture,
        StreamMode::EventsShared {
            autoconvert: true,
            buffer_duration_hns: 0,
        },
        None,
    )?;
    let event = input.set_get_eventhandle()?;
    let reader = input.get_audiocaptureclient()?;
    let mut output = d.get_iaudioclient()?;
    output.initialize_client(
        &fmt,
        Direction::Render,
        StreamMode::PollingShared {
            autoconvert: true,
            buffer_duration_hns: 400_000,
        },
        None,
    )?;
    let writer = output.get_audiorenderclient()?;
    let mut queue = std::collections::VecDeque::new();
    input.start_stream()?;
    writer.write_to_device(&[0u8; 960 * 8], None)?;
    output.start_stream()?;
    for _ in 0..15 {
        let _ = event.wait_for_event(50);
        if reader.get_next_packet_size()?.unwrap_or(0) > 0 {
            reader.read_from_device_to_deque(&mut queue)?;
            if !queue.is_empty() {
                break;
            }
        }
        let bytes = output.get_available_space_in_frames()?.min(480) as usize * 8;
        if bytes != 0 {
            writer.write_to_device(&vec![0; bytes], None)?;
        }
    }
    input.stop_stream()?;
    output.stop_stream()?;
    assert!(!queue.is_empty());
    assert!(queue.iter().all(|v| *v == 0));
    Ok(())
}

fn db_text(value: f32) -> String {
    // f64: at a million dB, f32 cannot hold the hundredths.
    let n = (f64::from(value) * 100.).round() / 100.;
    if n == 0. { "0".into() } else { n.to_string() }
}
fn parse_gain(s: &str) -> Option<f32> {
    let s = s.trim().replace(',', ".");
    if s.trim_start_matches('+')
        .chars()
        .any(|c| !c.is_ascii_digit() && c != '.')
    {
        return None;
    }
    s.parse::<f32>().ok().filter(|v| v.is_finite())
}

fn boost_ui(
    ui: &mut Ui,
    en: bool,
    current: Plan,
    draft: &mut Option<String>,
    busy: bool,
) -> Option<Plan> {
    let t = |a, b| tr(en, a, b);
    let b = current.before;
    let small = controls::compact(ui);
    let h = if small { 32. } else { 38. };
    let width = ui.available_width();
    let head = ui
        .allocate_space(vec2(width, if small { 18. } else { 23. }))
        .1;
    let f = font(if small { 13. } else { 15. }, true);
    ui.painter().text(
        head.left_center(),
        Align2::LEFT_CENTER,
        t("Zesílení mikrofonu", "Microphone boost"),
        f.clone(),
        GOLD,
    );
    let now = format!("{}  {} dB", t("Nyní", "Now"), db_text(current.total()));
    ui.painter()
        .text(head.right_center(), Align2::RIGHT_CENTER, now, f, TEXT);
    let row = ui.allocate_space(vec2(width, h)).1;
    let button = row.with_min_x(row.right() - if small { 72. } else { 100. });
    let gap = if small { 10. } else { 16. };
    let num = row
        .with_max_x(button.left() - gap)
        .with_min_x(button.left() - gap - if small { 90. } else { 112. });
    let slider = row.with_max_x(num.left() - gap);
    let rail = slider.shrink2(vec2(7., 0.));
    let resp = ui
        .interact(slider, ui.id().with("mic-gain"), Sense::click_and_drag())
        .on_hover_cursor(CursorIcon::PointingHand);
    // Keep fine control in the normal range. Larger values are entered directly.
    let boundary = if b.max > b.min { 0.70 } else { 0. };
    let beyond = 30.;
    let mut value = draft.clone().unwrap_or_else(|| db_text(current.total()));
    if let Some(pos) = resp.interact_pointer_pos() {
        let ratio = ((pos.x - rail.left()) / rail.width()).clamp(0., 1.);
        let db = if ratio < boundary {
            b.min + ratio / boundary * (b.max - b.min)
        } else {
            b.max + (ratio - boundary) / (1. - boundary) * beyond
        };
        value = db_text(((db * 2.).round() / 2.).clamp(b.min, b.max + beyond));
        *draft = Some(value.clone());
    }
    if resp.has_focus() {
        let d = ui.input(|i| {
            i.num_presses(Key::ArrowRight) as i32 - i.num_presses(Key::ArrowLeft) as i32
        });
        if d != 0 {
            value = db_text(
                (parse_gain(&value).unwrap_or(current.total()) + d as f32 * 0.5)
                    .clamp(b.min, MAX_DB),
            );
            *draft = Some(value.clone());
        }
    }
    let edit = place(
        ui,
        num,
        TextEdit::singleline(&mut value)
            .id(ui.id().with("mic-gain-db"))
            .font(font(if small { 13. } else { 14. }, true))
            .char_limit(8)
            .horizontal_align(Align::Center)
            .vertical_align(Align::Center)
            .margin(Margin {
                left: 4,
                right: 26,
                top: 2,
                bottom: 2,
            }),
    );
    if edit.gained_focus()
        && let Some(mut state) = TextEdit::load_state(ui.ctx(), edit.id)
    {
        use eframe::egui::text::{CCursor, CCursorRange};
        state.cursor.set_char_range(Some(CCursorRange::two(
            CCursor::new(0),
            CCursor::new(value.chars().count()),
        )));
        state.store(ui.ctx(), edit.id);
    }
    if edit.changed() {
        *draft = Some(value.clone());
    }
    ui.painter().text(
        num.right_center() - vec2(8., 0.),
        Align2::RIGHT_CENTER,
        "dB",
        font(12., false),
        MUTED,
    );
    let want = parse_gain(&value);
    let plan = want.and_then(|x| current.requested(x));
    let at = |db: f32| {
        let ratio = if db < b.max && b.max > b.min {
            boundary * (db - b.min) / (b.max - b.min)
        } else {
            boundary + (1. - boundary) * (db - b.max) / beyond
        };
        rail.left() + rail.width() * ratio.clamp(0., 1.)
    };
    let x = at(want.unwrap_or(current.total()));
    let mid = at(b.max);
    let y = rail.center().y;
    ui.painter()
        .hline(rail.x_range(), y, Stroke::new(5_f32, layout::LINE));
    ui.painter().hline(
        mid..=rail.right(),
        y,
        Stroke::new(5_f32, Color32::from_rgb(58, 70, 105)),
    );
    if mid > rail.left() {
        ui.painter()
            .hline(rail.left()..=x.min(mid), y, Stroke::new(5_f32, GOLD));
    }
    if x > mid {
        ui.painter().hline(mid..=x, y, Stroke::new(5_f32, DIGITAL));
    }
    let count = ((b.max - b.min) / b.step).round() as usize;
    if count <= 12 {
        for i in 0..=count {
            let x = at(b.min + b.step * i as f32);
            ui.painter()
                .vline(x, y - 5. ..=y + 5., Stroke::new(1_f32, MUTED));
        }
    }
    if boundary > 0. {
        ui.painter()
            .vline(mid, y - 8. ..=y + 8., Stroke::new(1.5_f32, TEXT));
    }
    ui.painter()
        .circle_filled(pos2(x, y), 6., if x > mid { DIGITAL } else { GOLD });
    let can_apply = !busy && draft.is_some() && plan.is_some_and(Plan::changed);
    let mut action_ui = ui.new_child(UiBuilder::new().max_rect(button));
    if !can_apply {
        action_ui.disable();
    }
    let clicked = controls::button(
        &mut action_ui,
        button,
        if busy { "…" } else { t("Použít", "Apply") },
        can_apply,
        true,
    )
    .clicked();
    let limits = format!("{}–{} dB", db_text(b.min), db_text(MAX_DB));
    let (msg, color) = match plan {
        None => (
            format!(
                "{} {limits}",
                t("Zadej hodnotu v rozsahu", "Enter a value in the range")
            ),
            RED,
        ),
        Some(p) if p.extra > 0. => (
            format!(
                "Windows  {} dB   +   QUANT  {} dB",
                db_text(p.gain()),
                db_text(p.extra)
            ),
            DIGITAL,
        ),
        Some(p) if current.extra > 0. => (
            format!("Windows  {} dB   ·   QUANT  0 dB", db_text(p.gain())),
            green(),
        ),
        Some(p)
            if p.changed() || p.windows != p.base || (want.unwrap() - p.gain()).abs() > 0.005 =>
        {
            let mut line = format!("{} {} dB", t("Výsledek", "Result"), db_text(p.gain()));
            if p.windows != p.base || p.windows != current.windows {
                line = format!(
                    "{} dB  −  {} dB (Windows)  =  {} dB",
                    db_text(p.hardware),
                    db_text(p.base - p.windows),
                    db_text(p.gain())
                );
            }
            (line, if p.changed() { GOLD } else { MUTED })
        }
        _ => (
            format!(
                "Windows  {} dB   ·   QUANT  {} dB",
                db_text(b.max),
                db_text(MAX_DB)
            ),
            MUTED,
        ),
    };
    ui.label(
        RichText::new(msg)
            .font(font(if small { 12. } else { 13. }, false))
            .color(color),
    );
    if plan.is_some_and(|p| p.extra > 0.) {
        ui.label(RichText::new(t("Nad limit jen pro odposlech a záznamy QUANT. Vysoké hodnoty zkreslují zvuk.","Extra gain only affects QUANT monitoring and recordings. High values distort audio.")).color(GOLD).font(font(if small{12.}else{13.},false)));
    } else if plan.is_some() && current.extra == 0. && draft.is_none() {
        ui.label(RichText::new(t("Vyšší číslo napiš do pole. Nad limit Windows platí jen v QUANT.","Type a higher value in the box. Boost above the Windows limit only applies in QUANT.")).color(MUTED).font(font(if small{12.}else{13.},false)));
    }
    if can_apply && clicked { plan } else { None }
}

#[cfg(test)]
mod gain_tests {
    use super::*;
    fn initial() -> Plan {
        Plan::current(
            Range {
                min: 0.,
                max: 30.,
                step: 10.,
                db: 0.,
            },
            Some(Range {
                min: -34.5,
                max: 12.,
                step: 1.5,
                db: 12.,
            }),
            None,
        )
    }
    #[test]
    fn boost_above_the_windows_limit() {
        let p = initial();
        let huge = p.requested(MAX_DB).unwrap();
        assert_eq!(huge.gain(), p.target(30.).unwrap().gain());
        assert!((huge.total() - MAX_DB).abs() < 0.1);
        assert_eq!(db_text(MAX_DB - 30.), "999969");
        assert_eq!(p.requested(40.).unwrap().total(), 40.);
        assert!(p.requested(MAX_DB + 1.).is_none());
        assert_eq!(p.requested(20.).unwrap().extra, 0.);
        let soft = Plan::current(SOFTWARE_ONLY, None, None);
        assert_eq!(soft.requested(500.).unwrap().extra, 500.);
        let g = crate::sound::MicGain::new(MAX_DB);
        assert_eq!(g.sample(0.), 0.);
        assert_eq!(g.sample(f32::NAN), 0.);
        for x in [f32::MIN_POSITIVE, 1e-30, 0.5, -1.] {
            assert!(g.sample(x).abs() <= 1.);
        }
        assert_eq!(crate::sound::MicGain::new(0.).sample(0.3), 0.3);
    }
    #[test]
    fn input_validation_and_rounding() {
        let p = initial();
        assert_eq!(parse_gain(" 15,5 "), Some(15.5));
        assert_eq!(parse_gain("+7.5"), Some(7.5));
        for text in ["", "-2", "nan", "1e2", "∞", "1.2.3", "30.1", "31"] {
            assert!(parse_gain(text).and_then(|n| p.target(n)).is_none());
        }
        for i in 0..=300 {
            let want = i as f32 / 10.;
            let target = p.target(want).unwrap();
            assert!((target.gain() - want).abs() <= 0.751);
            assert!(target.windows <= 12.);
            assert_eq!(target.hardware % 10., 0.);
            assert_eq!(target.windows % 1.5, 0.);
        }
        let no_master = Plan::current(p.before, None, None);
        assert_eq!(no_master.target(8.).unwrap().gain(), 10.);
        assert_eq!(no_master.target(30.).unwrap().gain(), 30.);
    }
    #[test]
    fn gain_trim_does_not_accumulate() {
        let p = initial().target(15.).unwrap();
        assert_eq!(p.gain(), 15.5);
        let trim = Trim {
            base: p.base,
            hardware: p.hardware,
            input: p.windows,
        };
        let mut b = p.before;
        b.db = p.hardware;
        let mut i = p.input.unwrap();
        i.db = p.windows;
        let applied = Plan::current(b, Some(i), Some(trim));
        assert_eq!(applied.gain(), 15.5);
        assert!(!applied.target(15.).unwrap().changed());
        assert_eq!(applied.target(0.).unwrap().windows, 12.);
        let mut writes = vec![];
        applied
            .target(0.)
            .unwrap()
            .write(|s| {
                writes.push(s);
                Ok(())
            })
            .unwrap();
        assert_eq!(writes, [SetGain::Hardware(0.), SetGain::Windows(12.)]);
        i.db -= 3.;
        assert_eq!(Plan::current(b, Some(i), Some(trim)).base, i.db);
    }
    #[test]
    fn failed_boost_restores_input() {
        let mut writes = vec![];
        let result = initial().target(8.5).unwrap().write(|s| {
            writes.push(s);
            if matches!(s, SetGain::Hardware(_)) {
                return Err("unavailable".into());
            }
            Ok(())
        });
        assert!(result.is_err());
        assert_eq!(
            writes,
            [
                SetGain::Windows(10.5),
                SetGain::Hardware(10.),
                SetGain::Windows(12.)
            ]
        );
    }
    #[test]
    fn preview_survives_reads_until_apply() {
        let mut panel = Panel::demo();
        let (tx, rx) = mpsc::channel();
        panel.rx = Some(rx);
        panel.draft_example();
        let mut trims = HashMap::new();
        let mut extra = HashMap::new();
        let hub = capture::Hub::default();
        let mut v = std::mem::take(&mut Panel::demo().views[1]);
        tx.send((true, Ok(v))).unwrap();
        panel.receive(&mut trims, &mut extra, &hub);
        assert_eq!(panel.draft.as_deref(), Some("15"));
        assert!(trims.is_empty());
        v = std::mem::take(&mut Panel::demo().views[1]);
        v.applied = Some((12., 0.));
        v.input.as_mut().unwrap().db = 7.5;
        v.boost.as_mut().unwrap().db = 20.;
        tx.send((true, Ok(v))).unwrap();
        panel.receive(&mut trims, &mut extra, &hub);
        assert!(panel.draft.is_none());
        assert_eq!(trims["default"].input, 7.5);
        panel.draft_example();
        panel.stop_listening();
        assert!(panel.draft.is_none());
    }
}

#[test]
fn boost_control_requires_apply() {
    use eframe::egui::Event;
    let ctx = Context::default();
    let _icons = layout::theme(&ctx);
    let mut draft = None;
    let plan = Plan::current(
        Range {
            min: 0.,
            max: 30.,
            step: 10.,
            db: 0.,
        },
        Some(Range {
            min: -34.5,
            max: 12.,
            step: 1.5,
            db: 12.,
        }),
        None,
    );
    let mut frame = |events: Vec<Event>| {
        let mut action = None;
        let _ = ctx.run(
            RawInput {
                screen_rect: Some(Rect::from_min_size(Pos2::ZERO, vec2(319., 200.))),
                events,
                ..Default::default()
            },
            |ctx| {
                CentralPanel::default().frame(Frame::NONE).show(ctx, |ui| {
                    ui.spacing_mut().item_spacing.y = 7.;
                    action = boost_ui(ui, true, plan, &mut draft, false);
                });
            },
        );
        (draft.clone(), action)
    };
    let mouse = |x, pressed| {
        let pos = pos2(x, 41.);
        vec![
            Event::PointerMoved(pos),
            Event::PointerButton {
                pos,
                button: PointerButton::Primary,
                pressed,
                modifiers: Default::default(),
            },
        ]
    };
    assert!(frame(vec![]).1.is_none());
    assert!(frame(mouse(76., true)).1.is_none());
    let (typed, action) = frame(mouse(76., false));
    assert!(typed.is_some() && action.is_none());
    assert!(frame(mouse(194., true)).1.is_none());
    assert!(frame(mouse(194., false)).1.is_none());
    let (typed, action) = frame(vec![Event::Text("8,5".into())]);
    assert_eq!(typed.as_deref(), Some("8,5"));
    assert!(action.is_none());
    assert!(frame(mouse(284., true)).1.is_none());
    let (_, applied) = frame(mouse(284., false));
    assert_eq!(applied.unwrap().gain(), 8.5);
}

pub(super) fn deck_change(app: &str, delta: i32) -> Res<String> {
    let _apt = Apartment::open()?;
    let api = DeviceEnumerator::new()?;
    if delta == 0 {
        let d = api.get_default_device(Direction::Capture)?;
        let volume: IAudioEndpointVolume = unsafe { d.as_immdevice().Activate(CLSCTX_ALL, None)? };
        unsafe {
            let muted = !volume.GetMute()?.as_bool();
            volume.SetMute(muted, std::ptr::null())?;
            return Ok(if muted { "MIC OFF" } else { "MIC ON" }.into());
        }
    }
    let out = api.get_default_device(Direction::Render)?;
    let names = processes();
    let mut result = None;
    for session in sessions(&out)? {
        if names
            .get(&session.pid)
            .is_some_and(|(n, _)| n.eq_ignore_ascii_case(without_exe(app.trim())))
        {
            unsafe {
                let target =
                    (percent(session.volume.GetMasterVolume()?) as i32 + delta).clamp(0, 100);
                session
                    .volume
                    .SetMasterVolume(target as f32 / 100., std::ptr::null())?;
                result = Some(format!("{app}  {target}%"));
            }
        }
    }
    result.ok_or_else(|| "No audio session".into())
}
