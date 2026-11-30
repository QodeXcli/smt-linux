use opencv::core::Mat;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum CameraError {
    #[error("capture timeout")]
    Timeout,
    #[error("device not open")]
    NotOpen,
    #[error("clarity gate failed")]
    ClarityFailed,
}

/// رابط دوربین صنعتی
#[async_trait::async_trait]
pub trait Camera: Send + Sync {
    async fn open(&mut self) -> Result<(), CameraError>;
    async fn capture(&self) -> Result<Mat, CameraError>;
    async fn set_exposure(&self, us: u32) -> Result<(), CameraError>;
    async fn set_gain(&self, db: f32) -> Result<(), CameraError>;
    async fn set_light(&self, on: bool) -> Result<(), CameraError>;
    fn id(&self) -> &str;
}
