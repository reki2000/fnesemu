/* Linker script of the GameCube test programs: one text segment at
   0x80003100, the usual load address of a DOL, then one data segment. */
ENTRY(_start)

PHDRS
{
  text PT_LOAD FLAGS(5);
  data PT_LOAD FLAGS(6);
}

SECTIONS
{
  . = 0x80003100;
  .text : { *(.text.start) *(.text .text.*) } :text
  . = ALIGN(32);
  .rodata : { *(.rodata .rodata.*) *(.sdata2 .sdata2.*) } :data
  .data : { *(.data .data.*) *(.sdata .sdata.*) } :data
  . = ALIGN(32);
  __bss_start = .;
  .bss : { *(.sbss .sbss.*) *(.bss .bss.*) *(COMMON) } :data
  . = ALIGN(32);
  __bss_end = .;
  /DISCARD/ : { *(.comment) *(.eh_frame) *(.note*) }
}
