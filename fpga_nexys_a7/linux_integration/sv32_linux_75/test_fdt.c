extern int fdt_first_subnode(const void *, int);
extern int fdt_next_subnode(const void *, int);
int test_fdt(void){
 const void *fdt=(const void *)0x9e030000;
 int expected[]={0x94,0xc8,0x12c,0x288,0x2c8};
 int n=fdt_first_subnode(fdt,0);
 for(int i=0;i<5;i++){
  if(n!=expected[i])return 10+i;
  n=fdt_next_subnode(fdt,n);
 }
 return n==-1?1:20;
}
