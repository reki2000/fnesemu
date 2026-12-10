# Exception vector stubs and virtual-mode trampolines for irqtest.
#
# On exception entry the Gekko clears MSR[IR|DR|EE] and branches to physical
# 0x00000500 (external) or 0x00000900 (decrementer). Each stub saves r3/r4
# in SPRG0/SPRG1, stashes original SRR0/SRR1 at physical 0x0f00..0x0f07,
# and uses rfi to enter the virtual-mode trampoline with IR=1, DR=1, EE=0.

	.section .text, "ax"

	.globl vec_ext_start
	.globl vec_ext_end
vec_ext_start:
	mtsprg	0, 3
	mtsprg	1, 4
	mfsrr0	3
	mfsrr1	4
	stw	3, 0x0f00(0)
	stw	4, 0x0f04(0)
	lis	3, ext_trampoline@ha
	addi	3, 3, ext_trampoline@l
	mtsrr0	3
	li	4, 0x3032
	mtsrr1	4
	rfi
vec_ext_end:

	.globl vec_dec_start
	.globl vec_dec_end
vec_dec_start:
	mtsprg	0, 3
	mtsprg	1, 4
	mfsrr0	3
	mfsrr1	4
	stw	3, 0x0f00(0)
	stw	4, 0x0f04(0)
	lis	3, dec_trampoline@ha
	addi	3, 3, dec_trampoline@l
	mtsrr0	3
	li	4, 0x3032
	mtsrr1	4
	rfi
vec_dec_end:

	.macro SAVE_AND_CALL target
	stwu	1, -128(1)
	stw	0, 8(1)
	mfsprg	0, 0
	stw	0, 12(1)
	mfsprg	0, 1
	stw	0, 16(1)
	stw	5, 20(1)
	stw	6, 24(1)
	stw	7, 28(1)
	stw	8, 32(1)
	stw	9, 36(1)
	stw	10, 40(1)
	stw	11, 44(1)
	stw	12, 48(1)
	mfcr	0
	stw	0, 52(1)
	mflr	0
	stw	0, 56(1)
	mfctr	0
	stw	0, 60(1)
	mfxer	0
	stw	0, 64(1)
	lis	3, 0x8000
	lwz	0, 0x0f00(3)
	stw	0, 68(1)
	lwz	0, 0x0f04(3)
	stw	0, 72(1)

	bl	\target

	lwz	0, 68(1)
	mtsrr0	0
	lwz	0, 72(1)
	mtsrr1	0
	lwz	0, 64(1)
	mtxer	0
	lwz	0, 60(1)
	mtctr	0
	lwz	0, 56(1)
	mtlr	0
	lwz	0, 52(1)
	mtcr	0
	lwz	12, 48(1)
	lwz	11, 44(1)
	lwz	10, 40(1)
	lwz	9, 36(1)
	lwz	8, 32(1)
	lwz	7, 28(1)
	lwz	6, 24(1)
	lwz	5, 20(1)
	lwz	4, 16(1)
	lwz	3, 12(1)
	lwz	0, 8(1)
	addi	1, 1, 128
	rfi
	.endm

ext_trampoline:
	SAVE_AND_CALL handle_ext_irq

dec_trampoline:
	SAVE_AND_CALL handle_dec_irq
