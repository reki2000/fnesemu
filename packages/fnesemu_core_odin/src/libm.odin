// The functions of the C library that the results must agree with.
package ps2

foreign import libm "system:m"

@(default_calling_convention = "c")
foreign libm {
	atan :: proc(x: f64) -> f64 ---
	sin :: proc(x: f64) -> f64 ---
	exp :: proc(x: f64) -> f64 ---
	log :: proc(x: f64) -> f64 ---
}
