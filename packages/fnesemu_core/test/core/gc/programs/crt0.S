# Startup code of the GameCube test programs: sets the stack, clears the
# BSS and calls main. Nothing else of the machine is set up; the loader is
# expected to leave the CPU in the state the IPL leaves it in.

	.section .text.start, "ax"
	.globl _start
_start:
	# stack near the top of the 24 MiB of main memory, with a null back chain
	lis	1, 0x817f
	li	0, 0
	stwu	0, -16(1)

	# clear the BSS a word at a time; the linker script aligns both ends to 32
	lis	3, __bss_start@ha
	addi	3, 3, __bss_start@l
	lis	4, __bss_end@ha
	addi	4, 4, __bss_end@l
1:	cmplw	3, 4
	bge	2f
	stw	0, 0(3)
	addi	3, 3, 4
	b	1b
2:
	bl	main
3:	b	3b
