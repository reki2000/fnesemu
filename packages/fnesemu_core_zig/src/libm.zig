//! The functions of the C library that the results must agree with.

pub extern "c" fn atan(x: f64) f64;
pub extern "c" fn sin(x: f64) f64;
pub extern "c" fn exp(x: f64) f64;
pub extern "c" fn log(x: f64) f64;
