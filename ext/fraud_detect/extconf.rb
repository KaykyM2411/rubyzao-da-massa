require 'mkmf'

$CFLAGS << ' -O3 -fno-strict-aliasing -Wall'

have_func('rb_ext_ractor_safe', 'ruby.h')

create_makefile('fraud_detect')
