//! لایه API اینترپرایز برای اتصال UI به قابلیت‌های Vision و Planner
//! تمام endpointها Evidence-gated و صنعتی هستند.

pub mod feeder;
pub mod board;
pub mod path;
pub mod job;
pub mod verify;
pub mod state;
pub mod server;

pub use state::AppState;
pub use server::serve;
