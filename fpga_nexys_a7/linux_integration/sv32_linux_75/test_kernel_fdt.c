typedef int (*walk_fn)(const void *, int);
int test_fdt(void){
 const void *fdt=(const void *)0x9e030000;
 int expected[]={0x94,0x150,0x184,0x1e8,0x344,0x384};
 walk_fn first=(walk_fn)0xc03a44d8, next=(walk_fn)0xc03a453c;
 int n=first(fdt,0);
 for(int i=0;i<6;i++){
  if(n!=expected[i])return 10+i;
  n=next(fdt,n);
 }
 return n==-1?1:20;
}
