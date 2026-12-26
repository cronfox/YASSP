//! Outer transports must leave time for an inner timeout and its reply.
pub const wrapper_request_s: u32 = 30;
pub const ghost_request_s: u32 = wrapper_request_s + 5;
