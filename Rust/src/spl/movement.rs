// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 sol pbc

use super::enrollment::{Span, span};
use spl_client::keyed::{self, NativeMove, Operation, Restored};
use std::ffi::c_void;
use std::panic::{AssertUnwindSafe, catch_unwind};
use zeroize::Zeroizing;

#[repr(C)]
pub struct Moved {
    wire: Span,
    handle: Span,
    leaf: Span,
    device_key: Span,
    move_key: Span,
}

#[repr(C)]
pub struct Attempt {
    context: *mut c_void,
    current: extern "C" fn(*mut c_void) -> i32,
    read: extern "C" fn(*mut c_void, u32, *mut u8, usize) -> usize,
    receive: extern "C" fn(*mut c_void, *const Moved),
}

// All callbacks borrow the context on this thread. No ownership transfer.
#[unsafe(no_mangle)]
pub extern "C" fn solstone_prepare_move(
    context: *mut c_void,
    receive: extern "C" fn(*mut c_void, Span, Span, Span),
) {
    let _ = catch_unwind(|| {
        if !context.is_null()
            && let Some(key) = keyed::prepare_move()
        {
            receive(
                context,
                span(key.private_key.as_bytes()),
                span(&key.csr),
                span(&key.spki),
            );
        }
    });
}

fn revoked_for(failure: keyed::MoveFailure, predecessor: [u8; 16]) -> bool {
    matches!(failure, keyed::MoveFailure::Revoked(id) if id == predecessor)
}

impl Attempt {
    fn field(&self, index: u32, capacity: usize) -> Option<Zeroizing<Vec<u8>>> {
        let mut bytes = Zeroizing::new(vec![0; capacity]);
        let n = (self.read)(self.context, index, bytes.as_mut_ptr(), capacity);
        if n == 0 || n > capacity {
            return None;
        }
        bytes.truncate(n);
        Some(bytes)
    }

    fn run(&self) -> Option<bool> {
        if self.context.is_null() {
            return None;
        }
        let jid = self.field(0, 36)?;
        let ca = self.field(1, 65535)?;
        let handle = self.field(2, 16)?;
        let migration = self.field(3, 32)?;
        let op = self.field(4, 16)?;
        let nonce = self.field(5, 32)?;
        let csr = self.field(6, 65535)?;
        let spki = self.field(7, 65535)?;
        let pem = self.field(8, 4096)?;
        let route = keyed::decode_route_packed(&self.field(9, 65536)?)?;
        let attempt = NativeMove {
            jid: std::str::from_utf8(&jid).ok()?,
            predecessor: Restored {
                id: handle.as_slice().try_into().ok()?,
                migration: migration.as_slice().try_into().ok()?,
                ca_der: &ca,
            },
            route: &route,
            operation: Operation {
                id: op.as_slice().try_into().ok()?,
                nonce: nonce.as_slice().try_into().ok()?,
                csr: &csr,
                spki: &spki,
            },
            private_key: &pem,
        };
        super::ensure_apple_host_resolver();
        let reply = match keyed::resume_move(&attempt, || (self.current)(self.context) == 1) {
            Ok(reply) => reply,
            Err(failure) => return Some(revoked_for(failure, attempt.predecessor.id)),
        };
        let wire = Zeroizing::new(reply.response.wire()?);
        let successor = reply.response.successor();
        let moved = Moved {
            wire: span(&wire),
            handle: span(&successor),
            leaf: span(reply.response.leaf()),
            device_key: span(&reply.parents.dev),
            move_key: span(&reply.parents.mig),
        };
        (self.receive)(self.context, &moved);
        Some(false)
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn solstone_resume_move(attempt: Attempt) -> i32 {
    i32::from(matches!(
        catch_unwind(AssertUnwindSafe(|| attempt.run())),
        Ok(Some(true))
    ))
}

#[cfg(test)]
mod tests {
    use super::{keyed::MoveFailure, revoked_for};

    #[test]
    fn only_a_verified_refusal_for_the_predecessor_calls_for_pairing_again() {
        let id = [7; 16];
        assert!(revoked_for(MoveFailure::Revoked(id), id));
        assert!(!revoked_for(MoveFailure::Revoked([8; 16]), id));
        assert!(!revoked_for(MoveFailure::Unavailable, id));
        assert!(!revoked_for(MoveFailure::Uncertain, id));
    }
}
