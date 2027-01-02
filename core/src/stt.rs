use std::io::Cursor;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use hound::{SampleFormat, WavReader, WavSpec};
use reqwest::multipart::{Form, Part};
use serde_json::Value;
use tokio::io::AsyncWriteExt;
use tokio::sync::OnceCell;
use whisper_rs::{FullParams, SamplingStrategy, WhisperContext, WhisperContextParameters};

const MODEL_URL: &str = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.bin";

const DOWNLOAD_STALL: Duration = Duration::from_secs(60);

const TRANSCRIPTION_DEADLINE: Duration = Duration::from_secs(5 * 60);

const SPEC: WavSpec = WavSpec {
    channels: 1,
    sample_rate: 16_000,
    bits_per_sample: 16,
    sample_format: SampleFormat::Int,
};

pub enum Stt {
    Local(Whisper),
    Remote(Remote),
}

pub struct Whisper {
    path: PathBuf,
    url: String,
    client: reqwest::Client,
    context: OnceCell<Arc<WhisperContext>>,
}

pub struct Remote {
    url: String,
    model: String,
    key: Option<String>,
    fields: Vec<(String, String)>,
    client: reqwest::Client,
}

impl Stt {
    pub fn new(
        url: Option<String>,
        model: String,
        key_file: Option<PathBuf>,
        fields: Option<String>,
    ) -> Result<Self> {
        Ok(match url {
            Some(url) => {
                let key = key_file
                    .map(|path| {
                        std::fs::read_to_string(&path)
                            .map(|key| key.trim().to_string())
                            .with_context(|| format!("reading the key in {}", path.display()))
                    })
                    .transpose()?;
                let fields = fields
                    .map(|fields| {
                        url::form_urlencoded::parse(fields.as_bytes())
                            .into_owned()
                            .collect()
                    })
                    .unwrap_or_default();
                Self::remote(url, model, key, fields)
            }
            None => Self::local(
                dirs::data_dir()
                    .context("no data directory")?
                    .join("pigeond/ggml-small.bin"),
                MODEL_URL.into(),
            )?,
        })
    }

    pub fn local(path: PathBuf, url: String) -> Result<Self> {
        Ok(Self::Local(Whisper {
            path,
            url,
            client: reqwest::Client::builder()
                .read_timeout(DOWNLOAD_STALL)
                .build()?,
            context: OnceCell::new(),
        }))
    }

    pub fn remote(
        url: String,
        model: String,
        key: Option<String>,
        fields: Vec<(String, String)>,
    ) -> Self {
        Self::Remote(Remote {
            url,
            model,
            key,
            fields,
            client: reqwest::Client::new(),
        })
    }

    pub async fn transcribe(&self, wav: Vec<u8>) -> Result<String> {
        let samples = samples(&wav)?;
        let text = match self {
            Self::Local(whisper) => whisper.transcribe(samples).await?,
            Self::Remote(remote) => remote.transcribe(wav).await?,
        };
        Ok(text.trim().to_string())
    }
}

impl Whisper {
    async fn transcribe(&self, samples: Vec<f32>) -> Result<String> {
        let context = self.context().await?;
        tokio::task::spawn_blocking(move || {
            let mut state = context.create_state()?;
            let mut params = FullParams::new(SamplingStrategy::Greedy { best_of: 1 });
            params.set_language(Some("auto"));
            params.set_print_progress(false);
            params.set_print_timestamps(false);
            state.full(params, &samples)?;
            Ok(state.as_iter().map(|segment| segment.to_string()).collect())
        })
        .await?
    }

    async fn context(&self) -> Result<Arc<WhisperContext>> {
        self.context
            .get_or_try_init(|| async {
                if !tokio::fs::try_exists(&self.path).await? {
                    self.download().await?;
                }
                let path = self.path.clone();
                let context = tokio::task::spawn_blocking(move || {
                    WhisperContext::new_with_params(&path, WhisperContextParameters::default())
                })
                .await?
                .with_context(|| format!("loading {}", self.path.display()))?;
                Ok(Arc::new(context))
            })
            .await
            .cloned()
    }

    async fn download(&self) -> Result<()> {
        tracing::info!("downloading the Whisper model from {}", self.url);
        let directory = self.path.parent().context("the model has no directory")?;
        tokio::fs::create_dir_all(directory).await?;
        let partial = self.path.with_extension("part");
        let mut response = self
            .client
            .get(&self.url)
            .send()
            .await?
            .error_for_status()
            .with_context(|| format!("downloading {}", self.url))?;
        let mut file = tokio::fs::File::create(&partial).await?;
        while let Some(chunk) = response.chunk().await? {
            file.write_all(&chunk).await?;
        }
        file.sync_all().await?;
        tokio::fs::rename(&partial, &self.path).await?;
        Ok(())
    }
}

impl Remote {
    async fn transcribe(&self, wav: Vec<u8>) -> Result<String> {
        let form = self.fields.iter().fold(
            Form::new().text("model", self.model.clone()).part(
                "file",
                Part::bytes(wav)
                    .file_name("audio.wav")
                    .mime_str("audio/wav")?,
            ),
            |form, (name, value)| form.text(name.clone(), value.clone()),
        );
        let mut request = self
            .client
            .post(&self.url)
            .timeout(TRANSCRIPTION_DEADLINE)
            .multipart(form);
        if let Some(key) = &self.key {
            request = request.bearer_auth(key);
        }
        let response = request
            .send()
            .await
            .with_context(|| format!("transcribing at {}", self.url))?;
        let status = response.status();
        if !status.is_success() {
            let body = response.text().await.unwrap_or_default();
            bail!("transcribing at {}: {status} {body}", self.url);
        }
        let reply: Value = response
            .json()
            .await
            .with_context(|| format!("transcribing at {}", self.url))?;
        Ok(reply["text"]
            .as_str()
            .context("the transcription has no text")?
            .to_string())
    }
}

fn samples(wav: &[u8]) -> Result<Vec<f32>> {
    let reader = WavReader::new(Cursor::new(wav)).context("the audio is not WAV")?;
    if reader.spec() != SPEC {
        bail!("the audio must be 16 kHz mono 16-bit WAV");
    }
    let integers = reader
        .into_samples::<i16>()
        .collect::<Result<Vec<_>, _>>()?;
    let mut samples = vec![0.0; integers.len()];
    whisper_rs::convert_integer_to_float_audio(&integers, &mut samples)?;
    Ok(samples)
}

#[cfg(test)]
pub(crate) mod tests {
    use wiremock::matchers::{header, method, path};
    use wiremock::{Mock, MockServer, Request, ResponseTemplate};

    use super::*;

    fn carries(request: &Request, part: &str) -> bool {
        request
            .body
            .windows(part.len())
            .any(|window| window == part.as_bytes())
    }

    pub fn unreachable() -> Stt {
        Stt::remote(
            "http://127.0.0.1:9/".into(),
            "whisper-1".into(),
            None,
            vec![],
        )
    }

    pub fn speech() -> Vec<u8> {
        std::fs::read(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("stand-in/whisper/speech.wav"))
            .unwrap()
    }

    fn model() -> Vec<u8> {
        std::fs::read(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("stand-in/whisper/model.bin"))
            .unwrap()
    }

    pub async fn transcription_server(model: &str, text: &str) -> MockServer {
        let server = MockServer::start().await;
        let model = format!("name=\"model\"\r\n\r\n{model}\r\n");
        Mock::given(method("POST"))
            .and(path("/v1/audio/transcriptions"))
            .and(move |request: &Request| {
                carries(request, &model) && carries(request, r#"name="file"; filename="audio.wav""#)
            })
            .respond_with(
                ResponseTemplate::new(200).set_body_json(serde_json::json!({"text": text})),
            )
            .mount(&server)
            .await;
        server
    }

    fn wav(spec: WavSpec) -> Vec<u8> {
        let mut wav = Cursor::new(Vec::new());
        let mut writer = hound::WavWriter::new(&mut wav, spec).unwrap();
        for _ in 0..spec.channels {
            writer.write_sample(0i16).unwrap();
        }
        writer.finalize().unwrap();
        wav.into_inner()
    }

    #[tokio::test]
    async fn a_remote_backend_sends_its_model_and_returns_what_the_server_heard() {
        let server = transcription_server("small", " hello there ").await;
        let stt = Stt::remote(
            format!("{}/v1/audio/transcriptions", server.uri()),
            "small".into(),
            None,
            vec![],
        );

        let text = stt.transcribe(speech()).await.unwrap();

        assert_eq!(text, "hello there");
    }

    #[tokio::test]
    async fn a_remote_backend_sends_the_key_from_its_file_and_the_configured_fields() {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(header("authorization", "Bearer sk-test"))
            .and(|request: &Request| {
                carries(request, "name=\"chunking_strategy\"\r\n\r\nauto\r\n")
                    && carries(request, "name=\"prompt\"\r\n\r\nPigeon, Pi\r\n")
            })
            .respond_with(
                ResponseTemplate::new(200).set_body_json(serde_json::json!({"text": "heard"})),
            )
            .mount(&server)
            .await;
        let config = tempfile::tempdir().unwrap();
        let key = config.path().join("stt-key");
        std::fs::write(&key, "sk-test\n").unwrap();
        let stt = Stt::new(
            Some(format!("{}/v1/audio/transcriptions", server.uri())),
            "whisper-1".into(),
            Some(key),
            Some("chunking_strategy=auto&prompt=Pigeon%2C+Pi".into()),
        )
        .unwrap();

        let text = stt.transcribe(speech()).await.unwrap();

        assert_eq!(text, "heard");
    }

    #[test]
    fn a_key_file_that_cannot_be_read_stops_pigeond_naming_the_file() {
        let key = PathBuf::from("/nonexistent/stt-key");

        let error = Stt::new(
            Some("http://127.0.0.1:9/".into()),
            "whisper-1".into(),
            Some(key),
            None,
        )
        .err()
        .unwrap();

        assert_eq!(error.to_string(), "reading the key in /nonexistent/stt-key");
    }

    #[tokio::test(start_paused = true)]
    async fn a_remote_backend_that_stalls_fails_after_five_minutes() {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(
                ResponseTemplate::new(200)
                    .set_body_json(serde_json::json!({"text": "too late"}))
                    .set_delay(Duration::from_secs(60 * 60)),
            )
            .mount(&server)
            .await;
        let url = format!("{}/v1/audio/transcriptions", server.uri());
        let stt = Stt::remote(url.clone(), "whisper-1".into(), None, vec![]);

        let started = tokio::time::Instant::now();
        let error = tokio::time::timeout(
            TRANSCRIPTION_DEADLINE + Duration::from_secs(1),
            stt.transcribe(speech()),
        )
        .await
        .expect("the request outlived its deadline")
        .unwrap_err();
        let waited = started.elapsed();

        assert_eq!(error.to_string(), format!("transcribing at {url}"));
        assert!(
            error
                .chain()
                .find_map(|cause| cause.downcast_ref::<reqwest::Error>())
                .is_some_and(reqwest::Error::is_timeout),
            "{error:#}"
        );
        assert_eq!(waited, Duration::from_secs(5 * 60));
    }

    #[tokio::test]
    async fn a_remote_reply_that_is_not_json_reports_where_it_came_from() {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(ResponseTemplate::new(200).set_body_string("not json"))
            .mount(&server)
            .await;
        let url = format!("{}/v1/audio/transcriptions", server.uri());

        let error = Stt::remote(url.clone(), "whisper-1".into(), None, vec![])
            .transcribe(speech())
            .await
            .unwrap_err();

        assert_eq!(error.to_string(), format!("transcribing at {url}"));
    }

    #[tokio::test]
    async fn a_remote_backend_that_fails_reports_where_and_what_the_server_said() {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .respond_with(ResponseTemplate::new(422).set_body_string("unknown model"))
            .mount(&server)
            .await;
        let url = format!("{}/v1/audio/transcriptions", server.uri());

        let error = Stt::remote(url.clone(), "whisper-1".into(), None, vec![])
            .transcribe(speech())
            .await
            .unwrap_err();

        assert_eq!(
            error.to_string(),
            format!("transcribing at {url}: 422 Unprocessable Entity unknown model")
        );
    }

    #[tokio::test]
    async fn a_failed_model_download_is_reported_and_retried_on_the_next_recording() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .respond_with(ResponseTemplate::new(503))
            .up_to_n_times(1)
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .respond_with(ResponseTemplate::new(200).set_body_bytes(model()))
            .mount(&server)
            .await;
        let data = tempfile::tempdir().unwrap();
        let url = format!("{}/ggml-model.bin", server.uri());
        let stt = Stt::local(data.path().join("ggml-model.bin"), url.clone()).unwrap();

        let failed = stt.transcribe(speech()).await.unwrap_err();
        let retried = stt.transcribe(speech()).await;

        assert_eq!(failed.to_string(), format!("downloading {url}"));
        assert!(retried.is_ok(), "{retried:?}");
    }

    #[tokio::test]
    async fn the_local_backend_downloads_its_model_once_and_runs_it() {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/ggml-model.bin"))
            .respond_with(ResponseTemplate::new(200).set_body_bytes(model()))
            .expect(1)
            .mount(&server)
            .await;
        let data = tempfile::tempdir().unwrap();
        let stored = data.path().join("pigeond/ggml-model.bin");
        let stt = Stt::local(stored.clone(), format!("{}/ggml-model.bin", server.uri())).unwrap();

        let first = stt.transcribe(speech()).await;
        let second = stt.transcribe(speech()).await;

        assert!(first.is_ok(), "{first:?}");
        assert!(second.is_ok(), "{second:?}");
        assert_eq!(std::fs::read(stored).unwrap(), model());
    }

    #[tokio::test]
    async fn audio_that_is_not_16_khz_mono_wav_is_refused() {
        let stt = unreachable();
        let stereo = wav(WavSpec {
            channels: 2,
            sample_rate: 44_100,
            ..SPEC
        });

        let wrong_format = stt.transcribe(stereo).await.unwrap_err();
        let not_wav = stt.transcribe(b"not audio".to_vec()).await.unwrap_err();

        assert_eq!(
            wrong_format.to_string(),
            "the audio must be 16 kHz mono 16-bit WAV"
        );
        assert_eq!(not_wav.to_string(), "the audio is not WAV");
    }
}
