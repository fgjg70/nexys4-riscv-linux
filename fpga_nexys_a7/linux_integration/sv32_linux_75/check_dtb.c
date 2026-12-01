#include <stdio.h>
#include <stdlib.h>
#include <libfdt.h>
int main(int argc,char **argv){
 FILE *f=fopen(argv[1],"rb");if(!f)return 1;
 fseek(f,0,SEEK_END);long n=ftell(f);rewind(f);void *buf=malloc(n);if(!buf)return 2;fread(buf,1,n,f);fclose(f);
 printf("header=%d size=%d\n",fdt_check_header(buf),fdt_totalsize(buf));
 int off=-1;while((off=fdt_next_node(buf,off,NULL))>=0)printf("%04x %s\n",off,fdt_get_name(buf,off,NULL));
 printf("end=%d\n",off);free(buf);return 0;
}
