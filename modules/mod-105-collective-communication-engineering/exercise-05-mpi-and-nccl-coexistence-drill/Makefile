NCCL_HOME ?= /usr
MPI_CXX   ?= mpicxx

nccl_mpi_allreduce: nccl_mpi_allreduce.cu
	$(MPI_CXX) -O2 -std=c++17 $< \
	    -I$(NCCL_HOME)/include -L$(NCCL_HOME)/lib \
	    -lnccl -lcudart -o $@

.PHONY: clean
clean:
	rm -f nccl_mpi_allreduce
