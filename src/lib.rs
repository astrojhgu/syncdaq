#![allow(incomplete_features)]
#![feature(portable_simd)]
#![feature(generic_const_exprs)]

pub mod async_pipeline;
pub mod c_interface;
pub mod ctrl_msg;
pub mod default_cfg;
pub mod device_discovery;
pub mod firdecim2;
pub mod payload;
pub mod pipeline;
pub mod sdr;
pub mod tftp_server;
pub mod tftp_supervisor;
pub mod utils;
