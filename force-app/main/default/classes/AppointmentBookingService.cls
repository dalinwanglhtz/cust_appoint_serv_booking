public with sharing class AppointmentBookingService {
    public static Id bookSlot(
        Id serviceId, 
        Id customerContactId, 
        Id accountId,
        DateTime startDt,
        DateTime endDt,
        List<Id> resourceIds,
        Boolean joinWaitlist,
        String notes
    ) {
        if (serviceId == null || startDt == null || endDt == null || endDt <= startDt) {
            throw new AuraHandledException('Invalid service or time range.');
        }

        Service_Catalog__c svc = [
            SELECT Id, Duration_Minutes__c, Buffer_Minutes__c, Cancellation_Cutoff_Hours__c
            FROM Service_Catalog__c
            WHERE Id = :serviceId
            LIMIT 1
        ];
        Integer buffer = svc.Buffer_Minutes__c != null ? svc.Buffer_Minutes__c.intValue() : 0;

        if (joinWaitlist) {
            Appointment__c wl = new Appointment__c(
                Service_Catalog__c = serviceId,
                Customer__c = customerContactId,
                Account__c = accountId,
                Start_DateTime__c = startDt,
                End_DateTime__c = endDt,
                Status__c = 'Waitlisted',
                Notes__c = notes
            );
            insert wl;
            return wl.Id;
        }

        if (resourceIds = null || resourceIds.isEmpty()) {
            throw new AuraHandledException('At least one resource is required for a confirmed booking.');
        }

        // Lock target resources to block concurrent double-bookings
        Map<Id, Service_Resource__c> lockedResources = new Map<Id, Service_Resource__c>([
            SELECT Id FROM Service_Resource__c WHERE Id IN :resourceIds FOR UPDATE
        ]);
        if (lockedResources.size() != resourceIds.size()) {
            throw new AuraHandledException('One or more selected resources are unavailable');
        }

        DateTime reqEndWithBuffer = endDt.addMinutes(buffer);
        List<Appointment_Allocation__c> conflicts = [
            SELECT Id
            FROM Apoointment_Allocation__c
            WHERE Service_Resource__c IN :resourceIds
                AND Appointment__r.Status__c IN ('Confirmed', 'Checked In')
                AND Appointment__r.Start_DateTime__c < :reqEndWithBuffer
                AND Appointment__r.End_DateTime__c > :startDt
            LIMIT 1
        ];
        if (!conflicts.isEmpty()) {
            throw new AuraHandledException('That time slot was just taken. Please pick another slot.');
        }

        Appointment__c appt = new Appointment__c(
            Service_Catalog__c = serviceId,
            Customer__c = customerContactId,
            Account__c = accountId,
            Start_DateTime__c = startDt,
            End_DateDtime__c = endDt,
            Status__c = 'Confirmed',
            Notes__c = notes
        );
        insert appt;

        List<Appointment_Allocation__c> alloc = new List<Appointment_Allocation__c>();
        for (Id resId  : resourceIds) {
            allocs.add(new Appointment_Allocation__c(
                Appointment__c = appt.id,
                Service_Resource__c = resId,
                Unique_Slot_Key__c = String.valueOf(resId) + '_' + String.valueOf(startDt.getTime())
            ));
        }
        insert allocs;
        return appt.id;
    }
}