#pragma once

// Texel addition (not part of upstream Play--CodeGen).
// A code generator backend that emits no machine code. The Jitter IR is lowered to a
// compact bytecode which Jitter::InterpRun executes. No executable memory is needed,
// so it works where JIT is forbidden (iOS App Store builds).

#include <vector>
#include <map>
#include "Jitter_CodeGen.h"

namespace Jitter
{
	void InterpRun(const void* code, void* context);

	class CCodeGen_Interp : public CCodeGen
	{
	public:
		void GenerateCode(const StatementList&, unsigned int) override;
		void SetStream(Framework::CStream*) override;
		void RegisterExternalSymbols(CObjectFile*) const override;

		unsigned int GetAvailableRegisterCount() const override;
		unsigned int GetAvailableMdRegisterCount() const override;
		bool Has128BitsCallOperands() const override;
		bool CanHold128BitsReturnValueInRegisters() const override;
		bool SupportsExternalJumps() const override;
		bool SupportsCmpSelect() const override;
		uint32 GetPointerSize() const override;

	private:
		Framework::CStream* m_stream = nullptr;
	};
}
