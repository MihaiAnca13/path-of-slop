//! A deadline that a thread can sleep until, without polling: the engines that only node power, gem power and uptimes
//! need stop when nobody asked for either for a while.

use std::sync::{Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

#[derive(Default)]
pub struct IdleTimer {
    deadline: Mutex<Option<Instant>>,
    changed: Condvar,
}

impl IdleTimer {
    fn deadline(&self) -> MutexGuard<'_, Option<Instant>> {
        self.deadline.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Sets the deadline `after` from now, replacing the one there was.
    pub fn restart(&self, after: Duration) {
        *self.deadline() = Some(Instant::now() + after);
        self.changed.notify_all();
    }

    /// Takes the deadline away: nothing is waiting to stop.
    pub fn clear(&self) {
        *self.deadline() = None;
        self.changed.notify_all();
    }

    /// Whether there is a deadline and it has passed.
    pub fn is_due(&self) -> bool {
        self.deadline().is_some_and(|deadline| Instant::now() >= deadline)
    }

    /// Sleeps until a deadline passes. The thread uses no CPU meanwhile: with no deadline it waits to be woken,
    /// with one it waits until then or until the deadline changes.
    pub fn wait_until_due(&self) {
        let mut deadline = self.deadline();
        loop {
            deadline = match *deadline {
                None => self.changed.wait(deadline).unwrap_or_else(|poisoned| poisoned.into_inner()),
                Some(at) => {
                    let now = Instant::now();
                    if now >= at {
                        return;
                    }
                    self.changed.wait_timeout(deadline, at - now).unwrap_or_else(|poisoned| poisoned.into_inner()).0
                }
            };
        }
    }
}

/// A call a thread can sleep until, without polling: [`Signal::wait`] returns once [`Signal::raise`] was called
/// since it last returned.
#[derive(Default)]
pub struct Signal {
    raised: Mutex<bool>,
    changed: Condvar,
}

impl Signal {
    pub fn raise(&self) {
        *self.raised.lock().unwrap_or_else(|poisoned| poisoned.into_inner()) = true;
        self.changed.notify_all();
    }

    pub fn wait(&self) {
        let mut raised = self.raised.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        while !*raised {
            raised = self.changed.wait(raised).unwrap_or_else(|poisoned| poisoned.into_inner());
        }
        *raised = false;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    #[test]
    fn it_wakes_at_the_deadline_and_not_before() {
        let timer = Arc::new(IdleTimer::default());
        assert!(!timer.is_due());
        let waiting = {
            let timer = timer.clone();
            std::thread::spawn(move || {
                let began = Instant::now();
                timer.wait_until_due();
                began.elapsed()
            })
        };
        // A deadline that is moved back keeps the thread waiting
        timer.restart(Duration::from_millis(50));
        std::thread::sleep(Duration::from_millis(20));
        timer.restart(Duration::from_millis(120));
        let waited = waiting.join().expect("the thread ends");
        assert!(waited >= Duration::from_millis(130), "{waited:?}");
        assert!(timer.is_due());
        timer.clear();
        assert!(!timer.is_due());
    }
}
