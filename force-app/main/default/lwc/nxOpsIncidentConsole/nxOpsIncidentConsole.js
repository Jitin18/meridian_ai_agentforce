import { LightningElement, api, track } from 'lwc';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import getIncidentView from '@salesforce/apex/NxOpsIncidentConsoleController.getIncidentView';
import decide from '@salesforce/apex/NxOpsIncidentConsoleController.decide';

const TERMINAL = new Set(['DONE', 'HALTED']);
const POLL_MS = 5000;
const AGENT_ICONS = {
    ORCHESTRATOR: 'utility:hierarchy', INVENTORY: 'utility:product_warehouse', SUPPLIER: 'utility:company',
    LOGISTICS: 'utility:travel_and_places', FINANCE: 'utility:moneybag', CUSTOMER: 'utility:user',
    COMPLIANCE: 'utility:shield', EXECUTION: 'utility:play'
};
const STATUS_CLASS = {
    COMPLETED: 'pill pill-ok', SUCCEEDED: 'pill pill-ok', VERIFIED: 'pill pill-ok', SKIPPED: 'pill pill-muted',
    FAILED: 'pill pill-bad', FAILED_PERMANENT: 'pill pill-bad', VERIFICATION_FAILED: 'pill pill-bad',
    FAILED_TRANSIENT: 'pill pill-warn', PENDING: 'pill pill-muted', RUNNING: 'pill pill-warn', COMPENSATED: 'pill pill-warn'
};
const usd = (v) => (v === undefined || v === null ? '—' : new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD' }).format(v));

export default class NxOpsIncidentConsole extends LightningElement {
    @api recordId;
    @track view;
    error;
    comments = '';
    busy = false;
    timer;

    connectedCallback() {
        this.load();
        this.timer = setInterval(() => {
            if (!this.view || !TERMINAL.has(this.view.incident.Stage__c)) {
                this.load();
            }
        }, POLL_MS);
    }

    disconnectedCallback() {
        clearInterval(this.timer);
    }

    async load() {
        try {
            this.view = await getIncidentView({ incidentId: this.recordId });
            this.error = undefined;
        } catch (e) {
            this.error = e?.body?.message || 'Unable to load incident.';
        }
    }

    get incident() {
        return this.view?.incident;
    }
    get plan() {
        return this.view?.plan;
    }
    get hasPlan() {
        return !!this.view?.plan;
    }
    get customerName() {
        return this.incident?.Customer__r?.Name || '—';
    }
    get revenueAtRisk() {
        return usd(this.incident?.Revenue_At_Risk__c);
    }
    get stageLabel() {
        return `${this.incident?.Status__c} · stage ${this.incident?.Stage__c}`;
    }
    get severityClass() {
        return `sev sev-${(this.incident?.Severity__c || 'LOW').toLowerCase()}`;
    }

    get timeline() {
        return (this.view?.tasks || []).map((t) => ({
            ...t,
            icon: AGENT_ICONS[t.Agent_Type__c] || 'utility:robot',
            pill: STATUS_CLASS[t.Task_Status__c] || 'pill',
            meta: [t.Stage__c, t.Parallel_Group__c, t.Round__c ? `round ${t.Round__c}` : null,
                t.Tool_Calls__c ? `${t.Tool_Calls__c} tool call(s)` : null,
                t.Duration_Ms__c != null ? `${t.Duration_Ms__c} ms` : null,
                t.Retry_Count__c ? `retries ${t.Retry_Count__c}` : null].filter(Boolean).join(' · ')
        }));
    }

    get options() {
        return (this.view?.options || []).map((o) => ({
            ...o,
            cost: usd(o.Recovery_Cost__c),
            margin: o.Revised_Margin_Pct__c != null ? `${o.Revised_Margin_Pct__c}%` : '—',
            rank: o.Rank__c || '—',
            rowClass: o.Recommended__c ? 'row-rec' : (o.Feasible__c ? '' : 'row-infeasible'),
            feasibleLabel: o.Feasible__c ? 'Feasible' : 'Infeasible',
            violations: (o.Violations__c || '').split(';').filter(Boolean).join(', ')
        }));
    }

    get planCost() {
        return usd(this.plan?.Estimated_Cost__c);
    }
    get planHashShort() {
        return this.plan?.Plan_Hash__c ? this.plan.Plan_Hash__c.substring(0, 12) : '';
    }
    get complianceFindings() {
        try {
            return JSON.parse(this.plan?.Compliance_Findings__c || '[]').map((f, i) => ({
                key: `${f.rule}-${i}`, ...f, icon: f.passed ? 'utility:success' : 'utility:error',
                variant: f.passed ? 'success' : 'error'
            }));
        } catch (e) {
            return [];
        }
    }
    get canApprove() {
        return this.view?.canApprove;
    }
    get awaitingApproval() {
        return this.plan?.Status__c === 'PENDING_APPROVAL';
    }
    get logs() {
        return (this.view?.logs || []).map((l) => ({ ...l, pill: STATUS_CLASS[l.Execution_Status__c] || 'pill' }));
    }
    get approvals() {
        return (this.view?.approvals || []).map((a) => ({
            ...a, who: a.Auto_Approved__c ? 'Policy (AUTO tier)' : a.Approver__r?.Name
        }));
    }
    get audits() {
        return this.view?.audits || [];
    }

    handleComments(e) {
        this.comments = e.target.value;
    }
    approve() {
        this.submit('APPROVED');
    }
    reject() {
        this.submit('REJECTED');
    }
    requestChanges() {
        this.submit('CHANGES_REQUESTED');
    }

    async submit(decision) {
        this.busy = true;
        try {
            const res = await decide({ planId: this.plan.Id, decision, comments: this.comments });
            this.dispatchEvent(new ShowToastEvent({
                title: res.success ? 'Decision recorded' : 'Decision refused',
                message: res.message, variant: res.success ? 'success' : 'error'
            }));
            this.comments = '';
            await this.load();
        } catch (e) {
            this.dispatchEvent(new ShowToastEvent({ title: 'Decision refused', message: e?.body?.message, variant: 'error' }));
        } finally {
            this.busy = false;
        }
    }
}
