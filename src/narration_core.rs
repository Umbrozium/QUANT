//! Platform-independent narration. Desktop capture and UI stay in their
//! platform modules. Samples here are normalized, mono and 48 kHz.
use std::{
    fs,
    io::{BufWriter, Seek, SeekFrom, Write as _},
    path::PathBuf,
};

pub const RATE: u32 = 48000;
pub const FRAME: usize = nnnoiseless::DenoiseState::FRAME_SIZE;
pub const MEASURE_SECS: f32 = 5.;

#[derive(Clone, serde::Serialize, serde::Deserialize, PartialEq, Debug)]
#[serde(default)]
pub struct Settings {
    pub mic: String,
    pub gain: f32,
    pub denoise: bool,
    pub low_cut: bool,
    pub leveler: bool,
}
impl Default for Settings {
    fn default() -> Self {
        Self {
            mic: String::new(),
            gain: 0.,
            denoise: true,
            low_cut: true,
            leveler: true,
        }
    }
}

pub fn db(x: f32) -> f32 {
    20. * x.max(1e-6).log10()
}

// Gain, 80 Hz low cut, RNNoise, a gentle 3:1 leveler and a soft limiter.
pub struct Chain {
    net: Box<nnnoiseless::DenoiseState<'static>>,
    last_in: f32,
    last_out: f32,
    env: f32,
}
impl Default for Chain {
    fn default() -> Self {
        Self::new()
    }
}

impl Chain {
    pub fn new() -> Self {
        Self {
            net: nnnoiseless::DenoiseState::new(),
            last_in: 0.,
            last_out: 0.,
            env: 0.,
        }
    }
    /// Apply only RNNoise to an already levelled recording. process_frame
    /// expects PCM-scale samples and delays output by one frame.
    pub fn denoise(&mut self, frame: &mut [f32; FRAME]) {
        let input = frame.map(|x| x * 32768.);
        let mut clean = [0.; FRAME];
        self.net.process_frame(&mut clean, &input);
        *frame = clean.map(|x| x / 32768.);
    }
    /// Returns the raw block after the low cut, before gain, for measuring.
    pub fn process(&mut self, s: &Settings, frame: &mut [f32; FRAME]) -> [f32; FRAME] {
        if s.low_cut {
            let a = 1. / (1. + std::f32::consts::TAU * 80. / RATE as f32);
            for x in frame.iter_mut() {
                let y = a * (self.last_out + *x - self.last_in);
                self.last_in = *x;
                self.last_out = y;
                *x = y;
            }
        }
        let raw = *frame;
        let gain = 10_f32.powf(s.gain.clamp(-20., 30.) / 20.);
        for x in frame.iter_mut() {
            *x *= gain;
        }
        if s.denoise {
            self.denoise(frame);
        }
        for x in frame.iter_mut() {
            if s.leveler {
                let level = x.abs();
                self.env += if level > self.env { 0.01 } else { 0.0002 } * (level - self.env);
                let over = db(self.env) + 24.;
                let reduce = if over > 0. { over * (2. / 3.) } else { 0. };
                *x *= 10_f32.powf((6. - reduce) / 20.);
            }
            let a = x.abs();
            if a > 0.89 {
                *x = x.signum() * (0.89 + 0.1 * ((a - 0.89) / 0.1).tanh());
            }
        }
        raw
    }
}

// 16-bit mono PCM. The sizes are written when the recording stops.
pub struct Wav {
    file: BufWriter<fs::File>,
    path: PathBuf,
    bytes: u32,
}
impl Wav {
    pub fn create(path: PathBuf) -> std::io::Result<Self> {
        let mut file = BufWriter::new(fs::File::create_new(&path)?);
        file.write_all(b"RIFF\0\0\0\0WAVEfmt ")?;
        for v in [16u32, 1 | (1 << 16), RATE, RATE * 2, 2 | (16 << 16)] {
            file.write_all(&v.to_le_bytes())?;
        }
        file.write_all(b"data\0\0\0\0")?;
        Ok(Self {
            file,
            path,
            bytes: 0,
        })
    }
    pub fn write(&mut self, frame: &[f32]) -> std::io::Result<()> {
        for x in frame {
            self.file
                .write_all(&((x.clamp(-1., 1.) * 32767.) as i16).to_le_bytes())?;
        }
        self.bytes += frame.len() as u32 * 2;
        Ok(())
    }
    pub fn finish(self) -> std::io::Result<PathBuf> {
        let mut file = self.file.into_inner().map_err(|e| e.into_error())?;
        file.seek(SeekFrom::Start(4))?;
        file.write_all(&(36 + self.bytes).to_le_bytes())?;
        file.seek(SeekFrom::Start(40))?;
        file.write_all(&self.bytes.to_le_bytes())?;
        file.sync_all()?;
        Ok(self.path)
    }
}

/// Picks a gain from five seconds of normal speech. Speech lands near
/// -20 dBFS with peaks below -3 dBFS. Returns (gain, denoise, voice, noise).
pub fn tune(mut blocks: Vec<f32>, peak: f32) -> Option<(f32, bool, f32, f32)> {
    if blocks.len() < 50 {
        return None;
    }
    blocks.sort_by(f32::total_cmp);
    let noise = db(blocks[blocks.len() / 10]);
    let voice = db(blocks[blocks.len() * 9 / 10]);
    if voice - noise < 10. {
        return None;
    }
    let gain = ((-20. - voice).min(-3. - db(peak)).clamp(-20., 30.) * 2.).round() / 2.;
    Some((gain, noise + gain > -60., voice, noise))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tune_targets_speech_and_rejects_silence() {
        let mut blocks = vec![0.001; 100];
        blocks.extend(vec![0.03; 150]);
        let (gain, denoise, voice, _) = tune(blocks, 0.2).unwrap();
        assert!((voice - db(0.03)).abs() < 0.1);
        assert_eq!(
            gain,
            ((-20. - db(0.03)).min(-3. - db(0.2)) * 2.).round() / 2.
        );
        assert!(denoise);
        let mut calm = vec![0.0001; 100];
        calm.extend(vec![0.03; 150]);
        assert!(!tune(calm, 0.2).unwrap().1);
        assert!(tune(vec![0.01; 250], 0.02).is_none());
        assert!(tune(vec![0.1; 10], 0.5).is_none());
    }
    #[test]
    fn chain_limits_loud_input_and_wav_header_is_valid() {
        let mut chain = Chain::new();
        let s = Settings {
            gain: 30.,
            denoise: false,
            ..Default::default()
        };
        for _ in 0..20 {
            let mut frame = [0.8; FRAME];
            chain.process(&s, &mut frame);
            assert!(frame.iter().all(|x| x.abs() < 1.));
        }
        let dir = tempfile::tempdir().unwrap();
        let mut wav = Wav::create(dir.path().join("a.wav")).unwrap();
        wav.write(&[0.5; FRAME]).unwrap();
        let bytes = fs::read(wav.finish().unwrap()).unwrap();
        assert_eq!(bytes.len(), 44 + FRAME * 2);
        assert_eq!(&bytes[..4], b"RIFF");
        assert_eq!(
            u32::from_le_bytes(bytes[4..8].try_into().unwrap()),
            36 + FRAME as u32 * 2
        );
        assert_eq!(u32::from_le_bytes(bytes[24..28].try_into().unwrap()), RATE);
        assert_eq!(
            u32::from_le_bytes(bytes[40..44].try_into().unwrap()),
            FRAME as u32 * 2
        );
    }
}
