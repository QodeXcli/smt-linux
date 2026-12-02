use thiserror::Error;

#[derive(Debug, Error)]
pub enum MotionError {
    #[error("move failed")]
    MoveFailed,
    #[error("not homed")]
    NotHomed,
    #[error("limit hit")]
    Limit,
}

/// کنترلر حرکت صنعتی
#[async_trait::async_trait]
pub trait MotionController: Send + Sync {
    async fn move_to_xy(&self, x_mm: f64, y_mm: f64) -> Result<(), MotionError>;
    async fn move_to_feeder(&self, feeder_id: u32, nozzle_id: u32) -> Result<(), MotionError>;
    async fn is_in_position(&self) -> Result<bool, MotionError>;
}
