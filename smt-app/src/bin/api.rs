//! SMT API server binary.

use smt_app::api::serve;

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    tracing_subscriber::fmt::init();
    let addr = std::env::var("SMT_API_ADDR").unwrap_or_else(|_| "127.0.0.1:8080".into());
    serve(&addr).await
}
