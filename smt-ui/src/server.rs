//! The routes, and the seam the application fills.

use std::collections::HashMap;

use crate::camera_feed::{CameraStatus, FrameSource};
use crate::http::{Handler, Request, Response, ServerConfig};
use crate::state::{ActionOutcome, CameraPane, ConsoleState};

/// What the console asks of the application.
///
/// `smt-ui` sits **below** `smt-app` in the dependency graph (Axiom A8): it knows how to
/// render and route, and nothing about jobs, planners or links. The application
/// implements this trait and owns every decision about what an action is allowed to do.
pub trait ConsoleBackend: Send + Sync + 'static {
    /// The current state of everything the page shows.
    fn snapshot(&self) -> ConsoleState;

    /// Run one action and report what happened.
    ///
    /// ⚠ The backend — not this crate and not the browser — decides whether an action is
    /// permitted. A control the page renders as blocked must still be refused here if it
    /// is posted anyway: a disabled button is a courtesy, never a guard.
    fn act(&self, action: &str, params: &HashMap<String, String>) -> ActionOutcome;

    /// The camera panes.
    fn cameras(&self) -> &[Box<dyn FrameSource>];
}

/// Serve the console.
///
/// # Errors
/// An [`std::io::Error`] if the address cannot be bound.
pub fn serve<B: ConsoleBackend>(config: ServerConfig, backend: B) -> std::io::Result<()> {
    crate::http::serve(config, Console { backend })
}

/// The HTTP handler that turns requests into backend calls.
struct Console<B: ConsoleBackend> {
    backend: B,
}

impl<B: ConsoleBackend> Console<B> {
    /// Fill the camera panes from the sources, so the page never invents one.
    fn panes(&self) -> Vec<CameraPane> {
        self.backend
            .cameras()
            .iter()
            .map(|c| {
                let (live, unavailable, size) = match c.status() {
                    CameraStatus::Live { width, height } => (true, None, Some((width, height))),
                    CameraStatus::Unavailable { reason } => (false, Some(reason), None),
                };
                CameraPane {
                    id: c.id().to_string(),
                    title: c.title().to_string(),
                    why: c.why().to_string(),
                    live,
                    unavailable,
                    size,
                }
            })
            .collect()
    }

    fn state_json(&self) -> Response {
        let mut state = self.backend.snapshot();
        state.cameras = self.panes();
        match serde_json::to_string(&state) {
            Ok(json) => Response::json(json),
            Err(e) => Response::error(500, format!("could not render the console state: {e}")),
        }
    }
}

impl<B: ConsoleBackend> Handler for Console<B> {
    fn handle(&self, request: &Request) -> Response {
        match (request.method.as_str(), request.path.as_str()) {
            ("GET", "/") => Response::text("text/html; charset=utf-8", crate::assets::INDEX_HTML),
            ("GET", "/app.css") => {
                Response::text("text/css; charset=utf-8", crate::assets::APP_CSS)
            }
            ("GET", "/app.js") => {
                Response::text("application/javascript; charset=utf-8", crate::assets::APP_JS)
            }
            ("GET", "/api/state") => self.state_json(),
            ("POST", "/api/action") => {
                let Some(name) = request.param("name") else {
                    return Response::error(400, "the action's name is missing");
                };
                let outcome = self.backend.act(name, &request.query);
                match serde_json::to_string(&outcome) {
                    Ok(json) => Response::json(json),
                    Err(e) => Response::error(500, format!("could not render the outcome: {e}")),
                }
            }
            ("GET", path) if path.starts_with("/api/stream/") => {
                let id = path.trim_start_matches("/api/stream/").to_string();
                let known = self.backend.cameras().iter().any(|c| c.id() == id);
                if known {
                    Response::MjpegStream { stream: id }
                } else {
                    Response::error(404, "no camera by that name")
                }
            }
            ("GET", _) => Response::error(404, "no such page"),
            _ => Response::error(405, "that method is not accepted here"),
        }
    }

    fn next_frame(&self, stream: &str) -> Option<Vec<u8>> {
        self.backend.cameras().iter().find(|c| c.id() == stream)?.next_jpeg()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::camera_feed::NoCamera;
    use crate::state::{ActionOutcome, ConsoleState};
    use std::sync::Mutex;

    struct TestBackend {
        cameras: Vec<Box<dyn FrameSource>>,
        acted: Mutex<Vec<String>>,
    }

    impl TestBackend {
        fn new() -> Self {
            TestBackend { cameras: NoCamera::as_built(), acted: Mutex::new(Vec::new()) }
        }
    }

    impl ConsoleBackend for TestBackend {
        fn snapshot(&self) -> ConsoleState {
            ConsoleState { headline: "در حال آزمون".into(), ..ConsoleState::default() }
        }
        fn act(&self, action: &str, _params: &HashMap<String, String>) -> ActionOutcome {
            self.acted.lock().expect("lock").push(action.to_string());
            if action == "machine.stop" {
                ActionOutcome::ok(action, "ایست به هر سه کنترلر فرستاده شد")
            } else {
                ActionOutcome::refused(action, "این دستور در این نسخه مجاز نیست")
            }
        }
        fn cameras(&self) -> &[Box<dyn FrameSource>] {
            &self.cameras
        }
    }

    fn get(path: &str) -> Request {
        Request { method: "GET".into(), path: path.into(), query: HashMap::new(), body: Vec::new() }
    }

    fn body_of(r: &Response) -> String {
        match r {
            Response::Fixed { body, .. } => String::from_utf8_lossy(body).into_owned(),
            Response::MjpegStream { stream } => format!("stream:{stream}"),
        }
    }

    #[test]
    fn the_state_route_fills_the_camera_panes_from_the_sources() {
        let console = Console { backend: TestBackend::new() };
        let body = body_of(&console.handle(&get("/api/state")));
        let state: ConsoleState = serde_json::from_str(&body).expect("valid JSON");
        assert_eq!(state.cameras.len(), 2);
        assert!(state.cameras.iter().all(|c| !c.live));
        assert!(state.cameras.iter().all(|c| c.unavailable.is_some()));
    }

    #[test]
    fn a_blocked_action_posted_directly_is_still_refused_by_the_backend() {
        let console = Console { backend: TestBackend::new() };
        let mut req = Request {
            method: "POST".into(),
            path: "/api/action".into(),
            query: HashMap::new(),
            body: Vec::new(),
        };
        req.query.insert("name".into(), "zmc.move".into());
        let outcome: ActionOutcome =
            serde_json::from_str(&body_of(&console.handle(&req))).expect("valid JSON");
        assert!(!outcome.ok, "the page's disabled button is a courtesy, not the guard");
    }

    #[test]
    fn a_stream_for_an_unknown_camera_is_a_404_rather_than_an_empty_stream() {
        let console = Console { backend: TestBackend::new() };
        match console.handle(&get("/api/stream/nope")) {
            Response::Fixed { status, .. } => assert_eq!(status, 404),
            Response::MjpegStream { .. } => panic!("an unknown camera must not open a stream"),
        }
    }

    #[test]
    fn a_known_camera_opens_a_stream_and_a_pane_with_no_source_ends_it_at_once() {
        let console = Console { backend: TestBackend::new() };
        match console.handle(&get("/api/stream/top-mark")) {
            Response::MjpegStream { stream } => assert_eq!(stream, "top-mark"),
            Response::Fixed { .. } => panic!("a known camera opens a stream"),
        }
        assert!(console.next_frame("top-mark").is_none());
    }

    #[test]
    fn the_page_and_its_assets_are_served() {
        let console = Console { backend: TestBackend::new() };
        assert!(body_of(&console.handle(&get("/"))).contains("<html"));
        assert!(!body_of(&console.handle(&get("/app.css"))).is_empty());
        assert!(!body_of(&console.handle(&get("/app.js"))).is_empty());
    }
}
